import Foundation

/// Authorization Code + PKCE against Google's OAuth endpoints for Antigravity.
///
/// Supports both a loopback listener on `127.0.0.1` (`/auth/callback`, trying
/// ports 51121...51125) and the hosted OOB paste page
/// (`https://antigravity.google/oauth-callback`), matching Claude's dual-mode
/// sign-in flow.
struct AntigravityLogin: OAuthLogin {
    static let loopbackPath = "/auth/callback"
    static let defaultPorts: [UInt16] = [51121, 51122, 51123, 51124, 51125]

    private let client: HTTPClient
    private let provider: AntigravityProvider
    private let preferredPorts: [UInt16]
    private let now: @Sendable () -> Date

    init(
        client: HTTPClient,
        provider: AntigravityProvider,
        preferredPorts: [UInt16] = AntigravityLogin.defaultPorts,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.client = client
        self.provider = provider
        self.preferredPorts = preferredPorts
        self.now = now
    }

    func begin(mode: LoginMode) async throws -> LoginSession {
        let pkce = PKCE.generate()
        let state = PKCE.randomState()

        switch mode {
        case .loopback:
            let server = LoopbackCallbackServer(preferredPorts: preferredPorts, path: Self.loopbackPath)
            let port: UInt16
            do {
                port = try await server.start()
            } catch LoopbackError.portsBusy(let ports) {
                throw LoginError.portsBusy(ports)
            }
            let redirectURI = "http://localhost:\(port)\(Self.loopbackPath)"
            let url = Self.authorizeURL(redirectURI: redirectURI, challenge: pkce.challenge, state: state)
            return LoginSession(authorizeURL: url, expectsManualCode: false) { _ in
                let code = try await OAuthFlow.awaitLoopbackCode(server: server, expectedState: state)
                return try await complete(code: code, redirectURI: redirectURI, verifier: pkce.verifier)
            }

        case .manualCode:
            let redirectURI = AntigravityEndpoints.manualRedirectURI
            let url = Self.authorizeURL(redirectURI: redirectURI, challenge: pkce.challenge, state: state)
            return LoginSession(authorizeURL: url, expectsManualCode: true) { pasted in
                let parsed = try Self.parsePastedCode(pasted, fallbackState: state)
                guard parsed.state == state else { throw LoginError.stateMismatch }
                return try await complete(code: parsed.code, redirectURI: redirectURI, verifier: pkce.verifier)
            }
        }
    }

    // MARK: Authorize

    static func authorizeURL(redirectURI: String, challenge: String, state: String) -> URL {
        OAuthFlow.authorizeURL(base: AntigravityEndpoints.authorizeURL, query: [
            ("client_id", AntigravityEndpoints.clientID),
            ("redirect_uri", redirectURI),
            ("response_type", "code"),
            ("scope", AntigravityEndpoints.scopes.joined(separator: " ")),
            ("access_type", "offline"),
            ("prompt", "select_account consent"),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            ("state", state),
        ])
    }

    /// Parses a pasted authorization value from the hosted callback page:
    /// accepts a full redirect URL (`...?code=...&state=...`), a `CODE#STATE`
    /// pair, or a bare authorization code. Rejects empty or whitespace-bearing
    /// values.
    static func parsePastedCode(_ pasted: String?, fallbackState: String) throws -> (code: String, state: String) {
        let text = (pasted ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LoginError.malformedCode }

        if let components = URLComponents(string: text),
           let scheme = components.scheme?.lowercased(),
           (scheme == "http" || scheme == "https") {
            guard let items = components.queryItems,
                  let code = items.first(where: { $0.name == "code" })?.value?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !code.isEmpty,
                  code.allSatisfy({ !$0.isWhitespace }) else {
                throw LoginError.malformedCode
            }
            let pastedState = items.first(where: { $0.name == "state" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (code, (pastedState?.isEmpty == false ? pastedState! : fallbackState))
        }

        let parts = text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let code = parts[0].trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty, code.allSatisfy({ !$0.isWhitespace }) else { throw LoginError.malformedCode }
        if parts.count == 2 {
            let state = parts[1].trimmingCharacters(in: .whitespaces)
            return (code, state.isEmpty ? fallbackState : state)
        }
        return (code, fallbackState)
    }

    // MARK: Exchange

    static func exchangeFields(code: String, redirectURI: String, verifier: String) -> [(String, String)] {
        [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", AntigravityEndpoints.clientID),
            ("client_secret", AntigravityEndpoints.clientSecret),
            ("code_verifier", verifier),
        ]
    }

    private func complete(code: String, redirectURI: String, verifier: String) async throws -> LoginResult {
        let request = OAuthFlow.formRequest(
            url: AntigravityEndpoints.tokenURL,
            fields: Self.exchangeFields(code: code, redirectURI: redirectURI, verifier: verifier),
            userAgent: AntigravityEndpoints.tokenUserAgent
        )
        let response = try await OAuthFlow.send(request, via: client)
        let object = try OAuthFlow.tokenObject(from: response)
        let (credential, idTokenEmail) = try Self.credential(from: object, now: now())

        let email: String
        if let confirmed = Self.usableEmail(idTokenEmail) {
            email = confirmed
        } else if let fetched = try? await provider.fetchUserInfoEmail(accessToken: credential.accessToken),
                  let confirmed = Self.usableEmail(fetched) {
            email = confirmed
        } else {
            try Task.checkCancellation()
            throw LoginError.providerDenied("Antigravity did not return a usable account email, so nothing was saved. Please try signing in again.")
        }
        try Task.checkCancellation()

        let profile = try? await provider.fetchProfile(credential: credential)
        try Task.checkCancellation()
        return LoginResult(
            credential: credential,
            email: email,
            planLabel: profile?.planLabel
        )
    }

    private static func usableEmail(_ raw: String?) -> String? {
        guard let email = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              email.count <= AccountStore.maximumStringLength,
              !email.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              email.range(of: #"^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        return email
    }

    static func credential(from object: [String: Any], now: Date) throws -> (credential: AccountCredential, email: String?) {
        guard let accessToken = OAuthFlow.string(object, "access_token") else {
            throw LoginError.tokenExchange("the token response had no access_token")
        }
        let idToken = OAuthFlow.string(object, "id_token")
        let idClaims = idToken.flatMap(JWTClaims.decode)
        let scopes = OAuthFlow.string(object, "scope")?
            .split(separator: " ").map(String.init) ?? AntigravityEndpoints.scopes
        let expiresAt: Date?
        if let seconds = OAuthFlow.seconds(object, "expires_in") {
            expiresAt = now.addingTimeInterval(seconds)
        } else {
            expiresAt = idClaims?.exp
        }
        let credential = AccountCredential(
            accessToken: accessToken,
            refreshToken: OAuthFlow.string(object, "refresh_token"),
            expiresAt: expiresAt,
            accountID: nil,
            scopes: scopes,
            idToken: idToken
        )
        return (credential, idClaims?.email)
    }
}
