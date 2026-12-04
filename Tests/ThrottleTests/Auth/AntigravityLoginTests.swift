import XCTest
@testable import Throttle

final class AntigravityLoginTests: XCTestCase {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    func testAuthorizeURLCarriesPKCEStateScopesAndOfflineConsent() throws {
        let url = AntigravityLogin.authorizeURL(
            redirectURI: "http://localhost:51121/auth/callback",
            challenge: "challenge-123",
            state: "state-xyz"
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "accounts.google.com")
        XCTAssertEqual(components.path, "/o/oauth2/v2/auth")

        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], AntigravityEndpoints.clientID)
        XCTAssertEqual(query["redirect_uri"], "http://localhost:51121/auth/callback")
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["scope"], AntigravityEndpoints.scopes.joined(separator: " "))
        XCTAssertEqual(query["access_type"], "offline")
        XCTAssertEqual(Set((query["prompt"] ?? "").split(separator: " ")), ["consent", "select_account"])
        XCTAssertEqual(query["code_challenge"], "challenge-123")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["state"], "state-xyz")
    }

    func testParsePastedCodeHandlesRawHashAndRedirectURL() throws {
        let raw = try AntigravityLogin.parsePastedCode("4/0A-raw-code", fallbackState: "st")
        XCTAssertEqual(raw.code, "4/0A-raw-code")
        XCTAssertEqual(raw.state, "st")

        let pair = try AntigravityLogin.parsePastedCode("4/0A-pair#returned-state", fallbackState: "st")
        XCTAssertEqual(pair.code, "4/0A-pair")
        XCTAssertEqual(pair.state, "returned-state")

        let full = try AntigravityLogin.parsePastedCode(
            "https://antigravity.google/oauth-callback?code=4%2F0A-url&state=url-state",
            fallbackState: "st"
        )
        XCTAssertEqual(full.code, "4/0A-url")
        XCTAssertEqual(full.state, "url-state")

        XCTAssertThrowsError(try AntigravityLogin.parsePastedCode("", fallbackState: "st")) { error in
            XCTAssertEqual(error as? LoginError, .malformedCode)
        }
        XCTAssertThrowsError(try AntigravityLogin.parsePastedCode("has spaces", fallbackState: "st")) { error in
            XCTAssertEqual(error as? LoginError, .malformedCode)
        }
        XCTAssertThrowsError(try AntigravityLogin.parsePastedCode("https://antigravity.google/oauth-callback?state=only", fallbackState: "st")) { error in
            XCTAssertEqual(error as? LoginError, .malformedCode)
        }
        XCTAssertThrowsError(try AntigravityLogin.parsePastedCode("https://antigravity.google/oauth-callback", fallbackState: "st")) { error in
            XCTAssertEqual(error as? LoginError, .malformedCode)
        }
        XCTAssertThrowsError(try AntigravityLogin.parsePastedCode("https://antigravity.google/oauth-callback#frag", fallbackState: "st")) { error in
            XCTAssertEqual(error as? LoginError, .malformedCode)
        }
    }

    func testLoopbackFlowReceivesCallbackAndCompletesExchange() async throws {
        let idToken = AuthTestSupport.unsignedJWT(["email": "loopback@example.com"])
        let tokenBody = """
        {"access_token":"\(FakeToken.googleAccess)","refresh_token":"\(FakeToken.googleRefresh)","expires_in":3600,"id_token":"\(idToken)"}
        """
        let profileBody = try TestFixtures.data("antigravity-load-code-assist")
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data(tokenBody.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: profileBody),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let login = AntigravityLogin(client: client, provider: provider, preferredPorts: [51181, 51182], now: { Self.fixedNow })

        let session = try await login.begin(mode: .loopback)
        XCTAssertFalse(session.expectsManualCode)
        let redirect = try XCTUnwrap(AuthTestSupport.queryValue(session.authorizeURL, "redirect_uri"))
        let state = try XCTUnwrap(AuthTestSupport.queryValue(session.authorizeURL, "state"))
        XCTAssertTrue(redirect.hasPrefix("http://localhost:5118"))

        async let resultTask = session.completion(nil)
        let callbackURL = try XCTUnwrap(URL(string: "\(redirect)?code=loop-code&state=\(state)"))
        let (status, _) = try await AuthTestSupport.get(callbackURL)
        XCTAssertEqual(status, 200)

        let result = try await resultTask
        XCTAssertEqual(result.email, "loopback@example.com")
        XCTAssertEqual(result.planLabel, "AI Pro")
    }

    func testManualCodeFlowExchangesAndReadsEmailFromIDTokenAndPlanFromLoadCodeAssist() async throws {
        let idToken = AuthTestSupport.unsignedJWT(["email": "ag-user@example.com", "exp": 1_800_003_600])
        let tokenBody = """
        {"access_token":"\(FakeToken.googleAccess)","refresh_token":"\(FakeToken.googleRefresh)","expires_in":3600,\
        "id_token":"\(idToken)","scope":"https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email"}
        """
        let profileBody = try TestFixtures.data("antigravity-load-code-assist")
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data(tokenBody.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: profileBody),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let login = AntigravityLogin(client: client, provider: provider, now: { Self.fixedNow })

        let session = try await login.begin(mode: .manualCode)
        XCTAssertTrue(session.expectsManualCode)
        let components = try XCTUnwrap(URLComponents(url: session.authorizeURL, resolvingAgainstBaseURL: false))
        let state = try XCTUnwrap(components.queryItems?.first(where: { $0.name == "state" })?.value)
        let redirect = try XCTUnwrap(components.queryItems?.first(where: { $0.name == "redirect_uri" })?.value)
        XCTAssertEqual(redirect, AntigravityEndpoints.manualRedirectURI)

        let result = try await session.completion("auth-code-1#\(state)")
        XCTAssertEqual(result.email, "ag-user@example.com")
        XCTAssertEqual(result.planLabel, "AI Pro")
        XCTAssertEqual(result.credential.accessToken, FakeToken.googleAccess)
        XCTAssertEqual(result.credential.refreshToken, FakeToken.googleRefresh)
        XCTAssertEqual(result.credential.expiresAt, Self.fixedNow.addingTimeInterval(3600))

        let tokenRequest = try XCTUnwrap(client.requests.first)
        XCTAssertEqual(tokenRequest.url, AntigravityEndpoints.tokenURL)
        let formBody = String(decoding: tokenRequest.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(formBody.contains("grant_type=authorization_code"))
        XCTAssertTrue(formBody.contains("code_verifier="))
        XCTAssertTrue(formBody.contains("client_secret="))
    }

    func testFallsBackToUserInfoWhenIDTokenOmitsEmail() async throws {
        let tokenBody = """
        {"access_token":"\(FakeToken.googleAccess)","refresh_token":"\(FakeToken.googleRefresh)","expires_in":3600}
        """
        let userInfoBody = #"{"email":"userinfo@example.com"}"#
        let client = AuthMockHTTPClient(responses: [
            HTTPResponse(statusCode: 200, headers: [:], body: Data(tokenBody.utf8)),
            HTTPResponse(statusCode: 200, headers: [:], body: Data(userInfoBody.utf8)),
            HTTPResponse(statusCode: 500, headers: [:], body: Data()),
        ])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let login = AntigravityLogin(client: client, provider: provider, now: { Self.fixedNow })

        let session = try await login.begin(mode: .manualCode)
        let result = try await session.completion("raw-code-no-state")
        XCTAssertEqual(result.email, "userinfo@example.com")
        XCTAssertNil(result.planLabel, "failed loadCodeAssist must not fail login")
        XCTAssertEqual(client.requests.count, 3)
        XCTAssertEqual(client.requests[1].url, AntigravityEndpoints.userInfoURL)
    }

    func testManualCodeStateMismatchThrowsWithoutTokenExchange() async throws {
        let client = AuthMockHTTPClient(responses: [])
        let provider = AntigravityProvider(client: client, now: { Self.fixedNow })
        let login = AntigravityLogin(client: client, provider: provider, now: { Self.fixedNow })

        let session = try await login.begin(mode: .manualCode)
        do {
            _ = try await session.completion("code#wrong-state")
            XCTFail("expected stateMismatch")
        } catch let error as LoginError {
            XCTAssertEqual(error, .stateMismatch)
        }
        XCTAssertTrue(client.requests.isEmpty)
    }
}
