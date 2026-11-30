import Foundation
import OSLog

/// Reads Google Antigravity subscription usage through the Cloud Code quota
/// summary endpoint, and spends a banked quota reset when the user asks for one.
///
/// The usage read never spends quota: `fetchStatus` only calls `loadCodeAssist`,
/// `retrieveUserQuotaSummary`, and the read-only `fetchAvailableModels`
/// fallback. The one spending call is `useReset`, which posts to
/// `AntigravityEndpoints.claimBankedReset` only on an explicit, confirmed user
/// action and never from a poll.
struct AntigravityProvider: UsageProvider {
    let provider: Provider = .antigravity

    private let client: HTTPClient
    private let now: @Sendable () -> Date
    /// Receives one line per non-200 response, with the bearer header removed.
    private let diagnostics: Diagnostics?
    /// Project IDs and plan labels learned from `loadCodeAssist` this launch.
    /// Memory only: project IDs are never persisted.
    private let profiles = AntigravityProfileCache()
    /// Last banked-reset reading and pending attempt pin per account.
    /// Memory only: reset IDs and project IDs are never persisted.
    private let resets = AntigravityResetCache()

    /// Retry window for an unanswered reset attempt: ten minutes from the first
    /// send, matching Claude's retry discipline.
    var resetRetryWindow: TimeInterval? { 600 }

    /// Longest the one-time `loadCodeAssist` read may take.
    private let profileBudget: TimeInterval
    static let profileMargin: TimeInterval = 0.5
    static let profileRefusalHold: TimeInterval = 3600

    static func profileHold(retryAfter: TimeInterval?) -> TimeInterval {
        guard let retryAfter, retryAfter.isFinite else { return profileRefusalHold }
        return min(max(retryAfter, 0), profileRefusalHold)
    }

    init(
        client: HTTPClient = URLSessionHTTPClient(),
        now: @escaping @Sendable () -> Date = Date.init,
        diagnostics: Diagnostics? = nil,
        profileBudget: TimeInterval = 4
    ) {
        self.client = client
        self.now = now
        self.diagnostics = diagnostics
        self.profileBudget = profileBudget
    }

    // MARK: - Usage

    func fetchStatus(account: Account, credential: AccountCredential) async throws -> AccountStatus {
        let generation = await resets.generation(account.id)
        let profile = await cachedOrLoadProfile(for: account, credential: credential, generation: generation)
        let projectID = profile?.projectID

        let summaryRequest = cloudCodeRequest(
            url: AntigravityEndpoints.quotaSummary,
            body: Self.projectBody(projectID),
            accessToken: credential.accessToken
        )
        let summaryResponse = try await send(summaryRequest)
        if summaryResponse.statusCode != 200 {
            await diagnose(
                .usage,
                accountID: account.id,
                request: summaryRequest,
                response: summaryResponse,
                retryAfter: retryAfter(from: summaryResponse),
                hiding: projectID.map { [$0] } ?? []
            )
        }

        let windows: [UsageWindow]
        let parsedResets: AntigravityResetGrants

        switch summaryResponse.statusCode {
        case 200:
            if let summaryWindows = try? AntigravityUsageParser.parseSummary(summaryResponse.body) {
                windows = summaryWindows
                parsedResets = AntigravityResetParser.parse(summaryResponse.body)
            } else {
                // Summary returned 200 with no usable buckets: fall back to
                // read-only `fetchAvailableModels`.
                windows = try await readAvailableModels(
                    accountID: account.id,
                    projectID: projectID,
                    credential: credential
                )
                parsedResets = AntigravityResetParser.parse(summaryResponse.body)
            }
        case 404, 501:
            windows = try await readAvailableModels(
                accountID: account.id,
                projectID: projectID,
                credential: credential
            )
            parsedResets = .absent
        case 401:
            Self.logger.error("Usage rejected with HTTP 401: \(Self.snippet(summaryResponse.body, hiding: projectID.map { [$0] } ?? []), privacy: .public)")
            throw UsageError.needsLogin
        case 403:
            let hidden = projectID.map { [$0] } ?? []
            if let message = Self.permissionRefusal(in: summaryResponse.body, hiding: hidden) {
                Self.logger.error("Usage forbidden for this account: \(message, privacy: .public)")
                throw UsageError.forbidden(reason: message)
            }
            Self.logger.error("Usage rejected with HTTP 403: \(Self.snippet(summaryResponse.body, hiding: hidden), privacy: .public)")
            throw UsageError.needsLogin
        case 429:
            let retry = retryAfter(from: summaryResponse)
            Self.logger.error("Usage rate limited; Retry-After \(retry.map { String(Int($0)) } ?? "absent", privacy: .public)s")
            throw UsageError.rateLimited(retryAfter: retry)
        case 300...399:
            throw UsageError.redirect
        default:
            throw UsageError.invalidResponse("HTTP \(summaryResponse.statusCode)")
        }

        await resets.remember(parsedResets, for: account.id, generation: generation)
        let fetchedAt = now()
        let kinds = parsedResets.kinds(at: fetchedAt)

        return AccountStatus(
            accountID: account.id,
            provider: .antigravity,
            email: account.email,
            windows: windows,
            fetchedAt: fetchedAt,
            state: .ok,
            planLabel: profile?.planLabel,
            resetCreditsAvailable: parsedResets.count.map { _ in 0 },
            resetKinds: kinds
        )
    }

    private func readAvailableModels(
        accountID: UUID,
        projectID: String?,
        credential: AccountCredential
    ) async throws -> [UsageWindow] {
        let request = cloudCodeRequest(
            url: AntigravityEndpoints.availableModels,
            body: Self.projectBody(projectID),
            accessToken: credential.accessToken
        )
        let response = try await send(request)
        if response.statusCode != 200 {
            await diagnose(
                .usage,
                accountID: accountID,
                request: request,
                response: response,
                retryAfter: retryAfter(from: response),
                message: "available-models fallback",
                hiding: projectID.map { [$0] } ?? []
            )
        }
        switch response.statusCode {
        case 200:
            return try AntigravityUsageParser.parseAvailableModels(response.body)
        case 401:
            throw UsageError.needsLogin
        case 403:
            if let message = Self.permissionRefusal(in: response.body, hiding: projectID.map { [$0] } ?? []) {
                throw UsageError.forbidden(reason: message)
            }
            throw UsageError.needsLogin
        case 429:
            throw UsageError.rateLimited(retryAfter: retryAfter(from: response))
        case 300...399:
            throw UsageError.redirect
        default:
            throw UsageError.invalidResponse("HTTP \(response.statusCode)")
        }
    }

    // MARK: - Profile (`loadCodeAssist`)

    private enum ProfileAnswer: Sendable {
        case read(AntigravityProfile)
        case refused(retryAfter: TimeInterval?)
    }

    /// Best-effort read of the account's Cloud AI Companion project and plan
    /// tier during browser login. Returns `nil` on non-200 or unreadable body.
    func fetchProfile(credential: AccountCredential, accountID: UUID? = nil) async throws -> AntigravityProfile? {
        if case .read(let profile) = try await requestProfile(credential: credential, accountID: accountID) {
            return profile
        }
        return nil
    }

    /// Best-effort read of the user's email from Google's userinfo endpoint,
    /// used during login only when `id_token` omits `email`.
    func fetchUserInfoEmail(accessToken: String) async throws -> String? {
        var request = URLRequest(url: AntigravityEndpoints.userInfoURL)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(AntigravityEndpoints.tokenUserAgent, forHTTPHeaderField: "User-Agent")

        let response = try await send(request)
        guard response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: response.body),
              let root = json as? [String: Any],
              let email = nonEmpty(root["email"] as? String) else {
            return nil
        }
        return email
    }

    private func requestProfile(credential: AccountCredential, accountID: UUID?) async throws -> ProfileAnswer {
        let request = cloudCodeRequest(
            url: AntigravityEndpoints.loadCodeAssist,
            body: Self.loadCodeAssistBody,
            accessToken: credential.accessToken
        )
        let response = try await send(request)
        guard response.statusCode == 200 else {
            let retry = retryAfter(from: response)
            await diagnose(.profile, accountID: accountID, request: request, response: response, retryAfter: retry)
            return .refused(retryAfter: retry)
        }
        guard let profile = AntigravityProfileParser.parse(response.body) else {
            return .refused(retryAfter: nil)
        }
        return .read(profile)
    }

    func accountDidSignIn(_ accountID: UUID) async {
        await profiles.forget(accountID)
        await resets.signIn(accountID)
    }

    private func cachedOrLoadProfile(
        for account: Account,
        credential: AccountCredential,
        generation: Int
    ) async -> AntigravityProfile? {
        if let known = await profiles.known(for: account.id) {
            return known
        }
        let started = now()
        if await profiles.isHeld(account.id, at: started) {
            return nil
        }
        var budget = profileBudget
        if let remaining = FetchBudget.remaining {
            budget = min(budget, remaining() - Self.profileMargin)
        }
        guard budget > 0 else { return nil }

        switch await boundedProfileRead(credential: credential, accountID: account.id, budget: budget) {
        case .answered(.read(let profile)):
            guard await resets.generation(account.id) == generation else { return nil }
            if let projectID = profile.projectID {
                await diagnostics?.hide([projectID])
            }
            await profiles.remember(profile, for: account.id)
            return profile
        case .answered(.refused(let retryAfter)):
            await profiles.hold(account.id, until: started.addingTimeInterval(Self.profileHold(retryAfter: retryAfter)))
            return nil
        case .failed, .outOfTime:
            return nil
        }
    }

    private enum ProfileRead: Sendable {
        case answered(ProfileAnswer)
        case failed
        case outOfTime
    }

    private func boundedProfileRead(
        credential: AccountCredential,
        accountID: UUID,
        budget: TimeInterval
    ) async -> ProfileRead {
        await withTaskGroup(of: ProfileRead.self) { group -> ProfileRead in
            group.addTask {
                do {
                    return .answered(try await requestProfile(credential: credential, accountID: accountID))
                } catch {
                    return .failed
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(budget))
                return .outOfTime
            }
            let first = await group.next() ?? .outOfTime
            group.cancelAll()
            return first
        }
    }

    // MARK: - Banked resets

    /// Spends one banked quota reset of the kind the owner chose: the one call
    /// in this adapter that spends anything, invoked only from an explicit,
    /// confirmed user click.
    ///
    /// Never reads usage inside a spend. Resolves `choice` against the last
    /// reading this launch, pins `(resetID, projectID, choice)` to `attemptID`
    /// before sending, scrubs every ID from diagnostics before any cut, and
    /// throws `needsLogin` on 401 so the scheduler refreshes once and resends
    /// with the same `attemptID`.
    func useReset(
        account: Account,
        credential: AccountCredential,
        attemptID: UUID,
        choice: ResetKind.Key?
    ) async throws -> ResetOutcome {
        let generation = await resets.generation(account.id)
        if await resets.isRetired(attemptID, for: account.id) {
            return .notAvailable
        }

        let resetID: String
        let projectID: String?
        if let pin = await resets.pinned(account.id, attemptID: attemptID) {
            guard pin.choice == choice else {
                throw UsageError.invalidResponse("reset not sent: the attempt was started for another kind")
            }
            resetID = pin.resetID
            projectID = pin.projectID
        } else {
            guard let reading = await resets.reading(account.id) else {
                return await resets.wasDroppedBySignIn(account.id) ? .notAvailable : .needsFreshReading
            }
            guard let kinds = reading.kinds(at: now()), !kinds.isEmpty else {
                return .noCredit
            }
            guard let choice else {
                return .needsFreshReading
            }
            switch reading.resolve(choice, at: now()) {
            case .grant(let id): resetID = id
            case .blocked(let reason): return .blocked(reason)
            case .absent: return .notAvailable
            }
            projectID = await profiles.known(for: account.id)?.projectID
        }
        guard await resets.generation(account.id) == generation else { return .notAvailable }

        let requestID = attemptID.uuidString.lowercased()
        let request = try resetRequest(
            projectID: projectID,
            resetID: resetID,
            requestID: requestID,
            accessToken: credential.accessToken
        )

        let idsToHide = [projectID, resetID, requestID].compactMap { $0 }
        await resets.pin(resetID, projectID: projectID, choice: choice, for: account.id, attemptID: attemptID)
        await diagnostics?.hide(idsToHide)

        let response = try await send(request, maxBodyBytes: AntigravityEndpoints.maxResetBodyBytes)
        if response.statusCode != 200 {
            await diagnose(
                .reset,
                accountID: account.id,
                request: request,
                response: response,
                retryAfter: retryAfter(from: response),
                hiding: idsToHide
            )
        }

        // Handle HTTP 429 rate-limiting before generic gRPC status mapping so
        // Google's standard 429 RESOURCE_EXHAUSTED throttle responses are not
        // misread as zero credits unless the body explicitly says resets are
        // exhausted and no Retry-After header is present.
        if response.statusCode == 429 {
            let retry = retryAfter(from: response)
            if retry != nil || !AntigravityResetParser.isExplicitCreditExhaustion(body: response.body) {
                throw UsageError.rateLimited(retryAfter: retry)
            }
        }

        if let mapped = AntigravityResetParser.claimOutcome(statusCode: response.statusCode, body: response.body) {
            return mapped
        }

        switch response.statusCode {
        case 401:
            Self.logger.error("Reset rejected with HTTP 401")
            throw UsageError.needsLogin
        case 403:
            if let message = Self.permissionRefusal(in: response.body, hiding: idsToHide) {
                Self.logger.error("Reset forbidden for this account: \(message, privacy: .public)")
                throw UsageError.forbidden(reason: message)
            }
            Self.logger.error("Reset rejected with HTTP 403")
            throw UsageError.needsLogin
        case 429:
            throw UsageError.rateLimited(retryAfter: retryAfter(from: response))
        case 300...399:
            throw UsageError.redirect
        default:
            Self.logger.error("Reset failed with HTTP \(response.statusCode, privacy: .public)")
            throw UsageError.httpStatus(response.statusCode)
        }
    }

    func resetRequest(
        projectID: String?,
        resetID: String,
        requestID: String,
        accessToken: String
    ) throws -> URLRequest {
        guard AntigravityEndpoints.isValidResetID(resetID),
              AntigravityEndpoints.isValidRequestID(requestID) else {
            throw UsageError.invalidResponse("reset not sent: malformed reset or request id")
        }
        if let projectID, !projectID.isEmpty, !AntigravityEndpoints.isValidProjectID(projectID) {
            throw UsageError.invalidResponse("reset not sent: malformed project id")
        }
        var body: [String: String] = [
            "resetId": resetID,
            "requestId": requestID,
        ]
        if let projectID, !projectID.isEmpty {
            body["project"] = projectID
        }
        let encoded = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return cloudCodeRequest(
            url: AntigravityEndpoints.claimBankedReset,
            body: encoded,
            accessToken: accessToken
        )
    }

    // MARK: - Refresh

    /// Rotates the access token against Google's OAuth token endpoint. Contains
    /// no cancellation checks on purpose so a refresh in flight always finishes
    /// and writes back cleanly.
    func refresh(credential: AccountCredential) async throws -> AccountCredential {
        guard let refreshToken = credential.refreshToken, !refreshToken.isEmpty else {
            throw UsageError.needsLogin
        }

        let request = OAuthFlow.formRequest(
            url: AntigravityEndpoints.tokenURL,
            fields: Self.refreshFields(refreshToken: refreshToken),
            userAgent: AntigravityEndpoints.tokenUserAgent
        )
        let response = try await send(request)
        if response.statusCode != 200 {
            await diagnose(.refresh, accountID: nil, request: request, response: response, retryAfter: retryAfter(from: response))
        }

        if isInvalidGrant(response) {
            throw UsageError.needsLogin
        }

        switch response.statusCode {
        case 200:
            return try rotatedCredential(from: response.body, previous: credential)
        case 400, 401:
            throw UsageError.needsLogin
        case 429:
            throw UsageError.rateLimited(retryAfter: retryAfter(from: response))
        case 300...399:
            throw UsageError.redirect
        default:
            throw UsageError.invalidResponse("HTTP \(response.statusCode)")
        }
    }

    static func refreshFields(refreshToken: String) -> [(String, String)] {
        [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", AntigravityEndpoints.clientID),
            ("client_secret", AntigravityEndpoints.clientSecret),
        ]
    }

    private func isInvalidGrant(_ response: HTTPResponse) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: response.body),
              let root = json as? [String: Any] else {
            return String(decoding: response.body, as: UTF8.self).contains("invalid_grant")
        }
        if let error = root["error"] as? String, error == "invalid_grant" { return true }
        return false
    }

    private func rotatedCredential(from body: Data, previous: AccountCredential) throws -> AccountCredential {
        guard let json = try? JSONSerialization.jsonObject(with: body),
              let root = json as? [String: Any] else {
            throw UsageError.invalidResponse("token response is not an object")
        }
        guard let accessToken = nonEmpty(root["access_token"] as? String) else {
            throw UsageError.invalidResponse("token response lacks access_token")
        }

        var expiresAt: Date?
        if let seconds = root["expires_in"] as? NSNumber {
            expiresAt = now().addingTimeInterval(seconds.doubleValue)
        } else if let text = root["expires_in"] as? String, let seconds = Double(text) {
            expiresAt = now().addingTimeInterval(seconds)
        }

        var scopes = previous.scopes
        if let scope = nonEmpty(root["scope"] as? String) {
            scopes = scope.split(separator: " ").map(String.init)
        }

        return AccountCredential(
            accessToken: accessToken,
            refreshToken: nonEmpty(root["refresh_token"] as? String) ?? previous.refreshToken,
            expiresAt: expiresAt,
            accountID: previous.accountID,
            scopes: scopes,
            refreshTokenExpiresAt: previous.refreshTokenExpiresAt,
            idToken: nonEmpty(root["id_token"] as? String) ?? previous.idToken
        )
    }

    // MARK: - Helpers

    private static let logger = Logger(subsystem: "ai.parslee.throttle", category: "AntigravityProvider")

    private static let loadCodeAssistBody: Data = {
        let payload: [String: Any] = [
            "metadata": [
                "ideType": "ANTIGRAVITY",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
    }()

    static func projectBody(_ projectID: String?) -> Data {
        guard let projectID, !projectID.isEmpty, AntigravityEndpoints.isValidProjectID(projectID) else {
            return Data("{}".utf8)
        }
        return (try? JSONSerialization.data(withJSONObject: ["project": projectID], options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private func cloudCodeRequest(url: URL, body: Data, accessToken: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(AntigravityEndpoints.accountUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = body
        return request
    }

    /// Extracts a redacted Google API permission error from a 403 JSON body
    /// (`{"error":{"status":"PERMISSION_DENIED","message":"…"}}`), or `nil`
    /// when the 403 is an auth failure rather than a permission refusal.
    static func permissionRefusal(in body: Data, hiding ids: [String] = []) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: body),
              let root = json as? [String: Any],
              let error = root["error"] as? [String: Any] else {
            return nil
        }
        let status = ((error["status"] as? String) ?? "").uppercased()
        guard status == "PERMISSION_DENIED" || status.contains("FORBIDDEN") else {
            return nil
        }
        var message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if message.isEmpty {
            message = "Access denied for this Antigravity account"
        }
        return Redactor.capped(message, hiding: ids, maxLength: 300)
    }

    private static func snippet(_ body: Data, hiding ids: [String] = []) -> String {
        Redactor.capped(String(decoding: body, as: UTF8.self), hiding: ids, maxLength: 300)
    }

    private func diagnose(
        _ kind: DiagnosticEvent.Kind,
        accountID: UUID?,
        request: URLRequest,
        response: HTTPResponse,
        retryAfter: TimeInterval? = nil,
        message: String? = nil,
        hiding ids: [String] = []
    ) async {
        guard let diagnostics else { return }
        let scrubbedBody: Data
        if ids.isEmpty {
            scrubbedBody = response.body
        } else {
            let text = ids.filter { !$0.isEmpty }.reduce(String(decoding: response.body, as: UTF8.self)) { out, id in
                out.replacingOccurrences(of: id, with: Redactor.idReplacement, options: .caseInsensitive)
            }
            scrubbedBody = Data(text.utf8)
        }
        let scrubbed = HTTPResponse(statusCode: response.statusCode, headers: response.headers, body: scrubbedBody)
        await diagnostics.record(DiagnosticEvent(
            ts: now(),
            provider: .antigravity,
            accountID: accountID,
            kind: kind,
            request: request,
            response: scrubbed,
            retryAfter: retryAfter,
            message: message
        ))
    }

    private func send(_ request: URLRequest, maxBodyBytes: Int = AntigravityEndpoints.maxBodyBytes) async throws -> HTTPResponse {
        do {
            return try await client.send(request, maxBodyBytes: maxBodyBytes)
        } catch UsageError.transport(let underlying) {
            throw UsageError.transport(RedactedTransportError(underlying))
        }
    }

    private func retryAfter(from response: HTTPResponse) -> TimeInterval? {
        guard let raw = response.header("Retry-After")?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else { return nil }
        if let seconds = TimeInterval(raw) {
            return max(0, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return max(0, date.timeIntervalSince(now()))
            }
        }
        return nil
    }

    private func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }
}

/// Per-launch in-memory cache of `loadCodeAssist` results (project ID and plan
/// label) and refusal holds. Never persisted.
private actor AntigravityProfileCache {
    private var known: [UUID: AntigravityProfile] = [:]
    private var notBefore: [UUID: Date] = [:]

    func known(for id: UUID) -> AntigravityProfile? {
        known[id]
    }

    func remember(_ profile: AntigravityProfile, for id: UUID) {
        known[id] = profile
        notBefore[id] = nil
    }

    func isHeld(_ id: UUID, at now: Date) -> Bool {
        guard let until = notBefore[id] else { return false }
        return now < until
    }

    func hold(_ id: UUID, until: Date) {
        notBefore[id] = until
    }

    func forget(_ id: UUID) {
        known[id] = nil
        notBefore[id] = nil
    }
}

/// Per-launch in-memory cache of banked reset readings and pinned reset
/// attempts for Antigravity accounts. Reset IDs, project IDs, and attempt IDs
/// are never persisted.
private actor AntigravityResetCache {
    struct Pin: Sendable {
        let attemptID: UUID
        let resetID: String
        let projectID: String?
        let choice: ResetKind.Key?
    }

    private var readings: [UUID: AntigravityResetGrants] = [:]
    private var droppedBySignIn: Set<UUID> = []
    private var pins: [UUID: Pin] = [:]
    private var retired: [UUID: Set<UUID>] = [:]
    private var generations: [UUID: Int] = [:]

    func generation(_ id: UUID) -> Int {
        generations[id, default: 0]
    }

    func reading(_ id: UUID) -> AntigravityResetGrants? {
        readings[id]
    }

    func wasDroppedBySignIn(_ id: UUID) -> Bool {
        droppedBySignIn.contains(id)
    }

    func remember(_ reading: AntigravityResetGrants, for id: UUID, generation: Int) {
        guard generations[id, default: 0] == generation else { return }
        readings[id] = reading
        droppedBySignIn.remove(id)
    }

    func pinned(_ id: UUID, attemptID: UUID) -> Pin? {
        guard let pin = pins[id], pin.attemptID == attemptID else { return nil }
        return pin
    }

    func pin(_ resetID: String, projectID: String?, choice: ResetKind.Key?, for id: UUID, attemptID: UUID) {
        pins[id] = Pin(attemptID: attemptID, resetID: resetID, projectID: projectID, choice: choice)
    }

    func isRetired(_ attemptID: UUID, for id: UUID) -> Bool {
        retired[id]?.contains(attemptID) ?? false
    }

    func signIn(_ id: UUID) {
        generations[id, default: 0] += 1
        if readings.removeValue(forKey: id) != nil {
            droppedBySignIn.insert(id)
        }
        if let old = pins.removeValue(forKey: id) {
            retired[id, default: []].insert(old.attemptID)
        }
    }
}

private struct RedactedTransportError: Error, CustomStringConvertible, CustomDebugStringConvertible {
    let underlying: Error

    init(_ underlying: Error) {
        self.underlying = underlying
    }

    var description: String {
        Redactor.redact(String(describing: underlying))
    }

    var debugDescription: String {
        Redactor.redact(String(reflecting: underlying))
    }

    var localizedDescription: String {
        Redactor.redact(underlying.localizedDescription)
    }
}
