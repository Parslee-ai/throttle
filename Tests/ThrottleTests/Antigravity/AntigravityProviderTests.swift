import XCTest
@testable import Throttle

final class AntigravityProviderTests: XCTestCase {
    private static let fixedNow = ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z")!

    private func makeAccount() -> Account {
        Account(id: UUID(), provider: .antigravity, email: "ag@example.com", sortIndex: 0)
    }

    private func makeCredential() -> AccountCredential {
        AccountCredential(
            accessToken: FakeToken.googleAccess,
            refreshToken: FakeToken.googleRefresh,
            expiresAt: Self.fixedNow.addingTimeInterval(3600),
            accountID: nil,
            scopes: AntigravityEndpoints.scopes
        )
    }

    // MARK: - Usage & profile caching

    func testFetchStatusCachesLoadCodeAssistAndParsesSummary() async throws {
        let profileData = try TestFixtures.data("antigravity-load-code-assist")
        let summaryData = try TestFixtures.data("antigravity-quota-summary")
        let changed = String(decoding: summaryData, as: UTF8.self)
            .replacingOccurrences(of: "0.72", with: "0.31")
            .replacingOccurrences(of: "2026-12-01T21:00:00Z", with: "2026-12-02T02:00:00Z")
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 200, headers: [:], body: summaryData),
            HTTPResponse(statusCode: 200, headers: [:], body: try TestFixtures.data("antigravity-available-models")),
            HTTPResponse(statusCode: 200, headers: [:], body: Data(changed.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: try TestFixtures.data("antigravity-available-models")),
        ])
        let clock = TestClock(start: Self.fixedNow)
        let provider = AntigravityProvider(client: client, now: { clock.now() })
        let account = makeAccount()

        let first = try await provider.fetchStatus(account: account, credential: makeCredential())
        XCTAssertEqual(first.provider, .antigravity)
        XCTAssertEqual(first.state, .ok)
        XCTAssertEqual(first.planLabel, "AI Pro")
        XCTAssertEqual(first.windows.count, 6)
        XCTAssertNil(first.resetCreditsAvailable)
        XCTAssertNil(first.resetKinds)

        // Second poll reuses only projectID/plan, not the summary.
        await clock.advance(by: 60)
        let second = try await provider.fetchStatus(account: account, credential: makeCredential())
        XCTAssertEqual(first.windows.first { $0.key == "scoped:Primary Models:5h" }?.usedPercent ?? -1, 28, accuracy: 0.001)
        XCTAssertEqual(second.windows.first { $0.key == "scoped:Primary Models:5h" }?.usedPercent ?? -1, 69, accuracy: 0.001)
        XCTAssertNotEqual(first.windows.first { $0.key == "scoped:Primary Models:5h" }?.resetsAt, second.windows.first { $0.key == "scoped:Primary Models:5h" }?.resetsAt)
        XCTAssertEqual(second.fetchedAt, Self.fixedNow.addingTimeInterval(60))
        XCTAssertEqual(second.planLabel, "AI Pro")
        XCTAssertEqual(client.requests.count, 5)
        XCTAssertEqual(client.requests[0].url, AntigravityEndpoints.loadCodeAssist)
        XCTAssertEqual(client.requests[1].url, AntigravityEndpoints.quotaSummary)
        XCTAssertEqual(client.requests[3].url, AntigravityEndpoints.quotaSummary)
        XCTAssertEqual(client.requests[1].value(forHTTPHeaderField: "User-Agent"), AntigravityEndpoints.accountUserAgent)
        let summaryBody = String(decoding: client.requests[1].httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(summaryBody.contains("example-companion-project"))
    }

    func testFallsBackToAvailableModelsWhenSummaryReturns404() async throws {
        let profileData = try TestFixtures.data("antigravity-load-code-assist")
        let modelsData = try TestFixtures.data("antigravity-available-models")
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 404, headers: [:], body: Data(#"{"error":{"code":404}}"#.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: modelsData),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let status = try await provider.fetchStatus(account: makeAccount(), credential: makeCredential())

        XCTAssertEqual(status.windows.map(\.key), ["scoped:Alpha Pro", "scoped:Beta Flash"])
        XCTAssertEqual(client.requests.map(\.url), [
            AntigravityEndpoints.loadCodeAssist,
            AntigravityEndpoints.quotaSummary,
            AntigravityEndpoints.availableModels,
        ])
    }

    func testHTTPErrorMapping() async throws {
        let account = makeAccount()
        let cred = makeCredential()

        // 401 -> needsLogin
        let c401 = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8)),
            HTTPResponse(statusCode: 401, headers: [:], body: Data()),
        ])
        do {
            _ = try await AntigravityProvider(client: c401, now: { Self.fixedNow }).fetchStatus(account: account, credential: cred)
            XCTFail("expected needsLogin")
        } catch UsageError.needsLogin {}

        // 403 PERMISSION_DENIED -> forbidden
        let c403 = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8)),
            HTTPResponse(statusCode: 403, headers: [:], body: Data(#"{"error":{"status":"PERMISSION_DENIED","message":"Not enabled"}}"#.utf8)),
        ])
        do {
            _ = try await AntigravityProvider(client: c403, now: { Self.fixedNow }).fetchStatus(account: account, credential: cred)
            XCTFail("expected forbidden")
        } catch UsageError.forbidden(let reason) {
            XCTAssertEqual(reason, "Not enabled")
        }

        // 429 with Retry-After -> rateLimited
        let c429 = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8)),
            HTTPResponse(statusCode: 429, headers: ["retry-after": "120"], body: Data()),
        ])
        do {
            _ = try await AntigravityProvider(client: c429, now: { Self.fixedNow }).fetchStatus(account: account, credential: cred)
            XCTFail("expected rateLimited")
        } catch UsageError.rateLimited(let retry) {
            XCTAssertEqual(retry, 120)
        }

        // 302 -> redirect
        let c302 = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8)),
            HTTPResponse(statusCode: 302, headers: [:], body: Data()),
        ])
        do {
            _ = try await AntigravityProvider(client: c302, now: { Self.fixedNow }).fetchStatus(account: account, credential: cred)
            XCTFail("expected redirect")
        } catch UsageError.redirect {}
    }

    // MARK: - Token refresh

    func testRefreshRotatesAccessTokenAndPreservesExistingRefreshToken() async throws {
        let newAccess = FakeToken.googleAccessPrefix + "rotated_access_token"
        let tokenBody = """
        {"access_token":"\(newAccess)","expires_in":3600,"token_type":"Bearer"}
        """
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data(tokenBody.utf8)),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let rotated = try await provider.refresh(credential: makeCredential())

        XCTAssertEqual(rotated.accessToken, newAccess)
        XCTAssertEqual(rotated.refreshToken, FakeToken.googleRefresh, "keeps existing refresh token when Google omits a new one")
        XCTAssertEqual(rotated.expiresAt, Self.fixedNow.addingTimeInterval(3600))
        let body = String(decoding: client.requests[0].httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains("grant_type=refresh_token"))
        XCTAssertTrue(body.contains("client_secret="))
    }

    func testRefreshInvalidGrantThrowsNeedsLogin() async throws {
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8)),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        do {
            _ = try await provider.refresh(credential: makeCredential())
            XCTFail("expected needsLogin")
        } catch UsageError.needsLogin {}
    }

    // MARK: - Banked resets

    func testUseResetNeverReadsUsageWhenUnread() async throws {
        let client = AuthMockHTTPClient(responses: [])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let outcome = try await provider.useReset(
            account: makeAccount(),
            credential: makeCredential(),
            attemptID: UUID(),
            choice: .full
        )
        XCTAssertEqual(outcome, .needsFreshReading)
        XCTAssertTrue(client.requests.isEmpty)
    }

    func testUseResetSpendsChosenKindPinsAttemptAndScrubsIDsFromDiagnostics() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThrottleAGDiag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppPaths(applicationSupportDirectory: tempDir)
        let diagnostics = Diagnostics(paths: paths)

        let profileData = try TestFixtures.data("antigravity-load-code-assist")
        let resetsData = try TestFixtures.data("antigravity-quota-summary-resets")
        let attemptID = UUID()
        let echo500 = """
        {"error":{"status":"INTERNAL","message":"boom for example-companion-project reset-full-soon \(attemptID.uuidString.lowercased()) \(FakeToken.googleLeakAccess)"}}
        """
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 200, headers: [:], body: resetsData),
            HTTPResponse(statusCode: 200, headers: [:], body: try TestFixtures.data("antigravity-available-models")),
            HTTPResponse(statusCode: 500, headers: [:], body: Data(echo500.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"quotaSummary":{}}"#.utf8)),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow }, diagnostics: diagnostics)
        let account = makeAccount()

        let status = try await provider.fetchStatus(account: account, credential: makeCredential())
        XCTAssertEqual(status.resetCreditsAvailable, 3)
        XCTAssertEqual(status.resetKinds?.count, 2)

        // Blocked kind sends nothing.
        let blocked = try await provider.useReset(account: account, credential: makeCredential(), attemptID: UUID(), choice: .weekly)
        XCTAssertEqual(blocked, .blocked(.usableOnlyAtLimit))
        XCTAssertEqual(client.requests.count, 3)

        // First attempt hits 500; IDs and tokens must be scrubbed from diagnostics.
        do {
            _ = try await provider.useReset(account: account, credential: makeCredential(), attemptID: attemptID, choice: .full)
            XCTFail("expected httpStatus(500)")
        } catch UsageError.httpStatus(500) {}

        let logText = (try? String(contentsOf: paths.diagnosticsFile, encoding: .utf8)) ?? ""
        XCTAssertFalse(logText.contains("example-companion-project"))
        XCTAssertFalse(logText.contains("reset-full-soon"))
        XCTAssertFalse(logText.contains(attemptID.uuidString.lowercased()))
        XCTAssertFalse(logText.contains(FakeToken.googleLeakAccess))

        // Resending the same attemptID with a different choice is refused without a POST.
        do {
            _ = try await provider.useReset(account: account, credential: makeCredential(), attemptID: attemptID, choice: .weekly)
            XCTFail("expected invalidResponse")
        } catch UsageError.invalidResponse {}
        XCTAssertEqual(client.requests.count, 4)

        // Resending the same attemptID with the same choice succeeds with the pinned resetId.
        let outcome = try await provider.useReset(account: account, credential: makeCredential(), attemptID: attemptID, choice: .full)
        XCTAssertEqual(outcome, .reset)
        XCTAssertEqual(client.requests.count, 5)
        XCTAssertEqual(client.requests[4].url, AntigravityEndpoints.claimBankedReset)
        let claimBody = try XCTUnwrap(JSONSerialization.jsonObject(with: client.requests[4].httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(claimBody["project"], "example-companion-project")
        XCTAssertEqual(claimBody["resetId"], "reset-full-soon")
        XCTAssertEqual(claimBody["requestId"], attemptID.uuidString.lowercased())

        // Sign-in retires the old attemptID so it can never be resent.
        await provider.accountDidSignIn(account.id)
        let retired = try await provider.useReset(account: account, credential: makeCredential(), attemptID: attemptID, choice: .full)
        XCTAssertEqual(retired, .notAvailable)
        XCTAssertEqual(client.requests.count, 5)
    }

    func testPermissionRefusalScrubsProjectIDFromErrorAndDiagnostics() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThrottleAG403-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppPaths(applicationSupportDirectory: tempDir)
        let diagnostics = Diagnostics(paths: paths)

        let profileData = try TestFixtures.data("antigravity-load-code-assist")
        let body403 = #"{"error":{"status":"PERMISSION_DENIED","message":"Caller lacks access to project example-companion-project"}}"#
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 403, headers: [:], body: Data(body403.utf8)),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow }, diagnostics: diagnostics)

        do {
            _ = try await provider.fetchStatus(account: makeAccount(), credential: makeCredential())
            XCTFail("expected forbidden")
        } catch UsageError.forbidden(let reason) {
            XCTAssertFalse(reason.contains("example-companion-project"))
            XCTAssertTrue(reason.contains("[id]"))
        }

        let logText = (try? String(contentsOf: paths.diagnosticsFile, encoding: .utf8)) ?? ""
        XCTAssertFalse(logText.contains("example-companion-project"))
    }

    func testExpiredBankedResetsSurfaceAsZeroNotSpendable() async throws {
        let profileData = try TestFixtures.data("antigravity-load-code-assist")
        let expiredSummary = """
        {
          "groups": [
            {"displayName": "Core", "buckets": [{"window": "5h", "remainingFraction": 0.5}]}
          ],
          "bankedResets": [
            {
              "resetId": "expired-reset",
              "displayLabel": "Full reset",
              "expireTime": "2026-11-01T00:00:00Z",
              "claimable": true,
              "remainingCount": 2
            }
          ]
        }
        """
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 200, headers: [:], body: Data(expiredSummary.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: try TestFixtures.data("antigravity-available-models")),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let status = try await provider.fetchStatus(account: makeAccount(), credential: makeCredential())
        XCTAssertNil(status.resetKinds)
        XCTAssertEqual(status.resetCreditsAvailable, 0, "expired resets must never surface as spendable")
    }

    func testUseReset429RateLimitVsExplicitNoCreditAnd401And403() async throws {
        let profileData = try TestFixtures.data("antigravity-load-code-assist")
        let resetsData = try TestFixtures.data("antigravity-quota-summary-resets")
        let rateLimit429 = #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Too many requests"}}"#
        let noCredit429 = #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"No remaining banked resets"}}"#
        let forbidden403 = #"{"error":{"code":403,"status":"PERMISSION_DENIED","message":"Reset blocked for example-companion-project"}}"#

        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 200, headers: [:], body: resetsData),
            HTTPResponse(statusCode: 200, headers: [:], body: try TestFixtures.data("antigravity-available-models")),
            HTTPResponse(statusCode: 429, headers: ["retry-after": "90"], body: Data(rateLimit429.utf8)),
            HTTPResponse(statusCode: 429, headers: [:], body: Data(noCredit429.utf8)),
            HTTPResponse(statusCode: 401, headers: [:], body: Data()),
            HTTPResponse(statusCode: 403, headers: [:], body: Data(forbidden403.utf8)),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        XCTAssertEqual(provider.resetRetryWindow, 600)

        let account = makeAccount()
        _ = try await provider.fetchStatus(account: account, credential: makeCredential())

        do {
            _ = try await provider.useReset(account: account, credential: makeCredential(), attemptID: UUID(), choice: .full)
            XCTFail("expected rateLimited")
        } catch UsageError.rateLimited(let retry) {
            XCTAssertEqual(retry, 90)
        }

        let noCredit = try await provider.useReset(account: account, credential: makeCredential(), attemptID: UUID(), choice: .full)
        XCTAssertEqual(noCredit, .noCredit)

        do {
            _ = try await provider.useReset(account: account, credential: makeCredential(), attemptID: UUID(), choice: .full)
            XCTFail("expected needsLogin")
        } catch UsageError.needsLogin {}

        do {
            _ = try await provider.useReset(account: account, credential: makeCredential(), attemptID: UUID(), choice: .full)
            XCTFail("expected forbidden")
        } catch UsageError.forbidden(let reason) {
            XCTAssertFalse(reason.contains("example-companion-project"))
        }
    }

    func test200EmptySummaryFallsBackToAvailableModelsAndSignInClearsProfileCache() async throws {
        let profileData = try TestFixtures.data("antigravity-load-code-assist")
        let modelsData = try TestFixtures.data("antigravity-available-models")
        let summaryData = try TestFixtures.data("antigravity-quota-summary")
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"groups":[]}"#.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: modelsData),
            HTTPResponse(statusCode: 200, headers: [:], body: profileData),
            HTTPResponse(statusCode: 200, headers: [:], body: summaryData),
            HTTPResponse(statusCode: 200, headers: [:], body: try TestFixtures.data("antigravity-available-models")),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let account = makeAccount()

        let first = try await provider.fetchStatus(account: account, credential: makeCredential())
        XCTAssertEqual(first.windows.map(\.key), ["scoped:Alpha Pro", "scoped:Beta Flash"])

        // Sign-in forgets cached profile so the next fetch reads loadCodeAssist again.
        await provider.accountDidSignIn(account.id)
        let second = try await provider.fetchStatus(account: account, credential: makeCredential())
        XCTAssertEqual(second.windows.count, 6)
        XCTAssertEqual(client.requests.map(\.url), [
            AntigravityEndpoints.loadCodeAssist,
            AntigravityEndpoints.quotaSummary,
            AntigravityEndpoints.availableModels,
            AntigravityEndpoints.loadCodeAssist,
            AntigravityEndpoints.quotaSummary,
            AntigravityEndpoints.availableModels,
        ])
    }
}
