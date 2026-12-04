import XCTest
@testable import Throttle

final class AntigravityIdentityTests: XCTestCase {
    private static func login(email: String?, userInfo: HTTPResponse, accessToken: String = FakeToken.googleAccess) async throws -> LoginResult {
        let idToken = AuthTestSupport.unsignedJWT(email.map { ["email": $0] } ?? [:])
        let token = """
        {"access_token":"\(accessToken)","refresh_token":"\(FakeToken.googleRefresh)","id_token":"\(idToken)"}
        """
        let client = AuthMockHTTPClient(responses: [
            AuthTestSupport.json(token), userInfo, AuthTestSupport.json("{}"),
        ])
        let provider = AntigravityProvider(client: client)
        let session = try await AntigravityLogin(client: client, provider: provider).begin(mode: .manualCode)
        return try await session.completion("synthetic-code")
    }

    func testUnknownIdentityCannotOverwriteLegacyPlaceholder() async throws {
        let f = PollingFixture()
        let credentials = RecordingCredentialStore()
        let store = AccountStore(credentials: credentials, paths: AppPaths(applicationSupportDirectory: f.directory))
        let legacy = try await store.add(provider: .antigravity, email: "Antigravity account",
                                         credential: AccountCredential(accessToken: FakeToken.googleAccess))
        let before = await store.accounts()
        let original = try credentials.load(for: legacy.id)
        let accountFile = AppPaths(applicationSupportDirectory: f.directory).accountsFile
        let originalJSON = try Data(contentsOf: accountFile)
        for email in [nil, "", "  ", "not-an-email", "a@@example.com", "a@", "@example.com", "a b@example.com"] as [String?] {
            let calls = credentials.calls
            do {
                let result = try await Self.login(email: email, userInfo: AuthTestSupport.json(403, "{}"))
                _ = try await store.add(provider: .antigravity, email: result.email, credential: result.credential)
                XCTFail("missing identity must fail before persistence: \(email ?? "nil")")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("nothing was saved"))
            }
            XCTAssertEqual(credentials.calls, calls, "identity failure must not reach credential persistence")
            let after = await store.accounts()
            XCTAssertEqual(after, before)
            XCTAssertEqual(try Data(contentsOf: accountFile), originalJSON)
            XCTAssertEqual(try credentials.load(for: legacy.id)?.accessToken, original?.accessToken)
            XCTAssertEqual(try credentials.load(for: legacy.id)?.refreshToken, original?.refreshToken)
        }
        await f.cleanUp()
    }

    func testInvalidIDTokenEmailUsesAuthenticatedUserInfo() async throws {
        let result = try await Self.login(email: "not-an-email", userInfo: AuthTestSupport.json(#"{"email":"other@example.com"}"#))
        XCTAssertEqual(result.email, "other@example.com")
    }

    func testMissingOrMalformedUserInfoFailsWithoutReturningLoginResult() async throws {
        for body in [#"{}"#, #"{"email":""}"#, #"{"email":"   "}"#, #"{"email":"not-an-email"}"#, #"{"email":42}"#] {
            do {
                _ = try await Self.login(email: nil, userInfo: AuthTestSupport.json(body))
                XCTFail("unusable userinfo must fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("nothing was saved"))
            }
        }
    }

    func testCancellationCannotReturnCredentialForPersistence() async throws {
        let task = Task { @Sendable in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AntigravityIdentityTests.login(email: "valid@example.com", userInfo: AuthTestSupport.json("{}"))
        }
        do {
            _ = try await task.value
            XCTFail("cancelled login must not return a result")
        } catch is CancellationError {}
    }

    func testDistinctIdentitiesPersistAndCaseInsensitiveRepeatKeepsUUID() async throws {
        let f = PollingFixture()
        var saved: [Account] = []
        for email in ["first@example.com", "second@example.com", "FIRST@example.com"] {
            let result = try await Self.login(email: email, userInfo: AuthTestSupport.json("{}"),
                                              accessToken: FakeToken.googleAccess + "-\(saved.count)")
            saved.append(try await f.store.add(provider: .antigravity, email: result.email, credential: result.credential))
        }
        XCTAssertNotEqual(saved[0].id, saved[1].id)
        XCTAssertEqual(saved[0].id, saved[2].id)
        XCTAssertEqual(try f.credentials.load(for: saved[0].id)?.accessToken, FakeToken.googleAccess + "-2")
        XCTAssertEqual(try f.credentials.load(for: saved[1].id)?.accessToken, FakeToken.googleAccess + "-1")
        let json = try String(contentsOf: AppPaths(applicationSupportDirectory: f.directory).accountsFile, encoding: .utf8)
        XCTAssertFalse(json.contains(FakeToken.googleAccess))
        XCTAssertFalse(json.contains(FakeToken.googleRefresh))
        let reloaded = try await AccountStore(credentials: f.credentials, paths: AppPaths(applicationSupportDirectory: f.directory)).load()
        XCTAssertEqual(Set(reloaded.map(\.id)), Set(saved.prefix(2).map(\.id)))
        await f.cleanUp()
    }

    func testBothModesRequestChooserWithoutLosingPKCEOrOfflineAccess() async throws {
        let client = AuthMockHTTPClient(responses: [])
        let provider = AntigravityProvider(client: client)
        for mode in [LoginMode.manualCode, .loopback] {
            let session = try await AntigravityLogin(client: client, provider: provider, preferredPorts: [51189]).begin(mode: mode)
            let query = Dictionary(uniqueKeysWithValues: AuthTestSupport.query(session.authorizeURL))
            XCTAssertEqual(Set((query["prompt"] ?? "").split(separator: " ")), ["consent", "select_account"])
            XCTAssertEqual(query["access_type"], "offline")
            XCTAssertEqual(query["code_challenge_method"], "S256")
            XCTAssertFalse((query["code_challenge"] ?? "").isEmpty)
            XCTAssertFalse((query["state"] ?? "").isEmpty)
            if mode == .loopback {
                let completion = Task { try await session.completion(nil) }
                completion.cancel()
                _ = try? await completion.value
            }
        }
    }
}
