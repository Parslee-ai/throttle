import XCTest
@testable import Throttle

@MainActor
final class AntigravityInventoryRefreshTests: XCTestCase {
    func testEligibleRefreshChangesInventoryPerAccountAndPersistsUnknownDuration() async throws {
        let f = PollingFixture(settings: PollSettings(stagger: 0))
        let client = InventorySequenceClient()
        let provider = AntigravityProvider(client: client, now: { f.clock.now() })
        let scheduler = PollScheduler(store: f.store, providers: [.antigravity: provider], resolver: f.resolver,
                                      cache: f.cache, settings: f.settings, clock: f.clock)
        let h = ModelHarness(fixture: f, scheduler: scheduler, identity: .current)
        let a = try await f.store.add(provider: .antigravity, email: "a@example.com",
                                     credential: AccountCredential(accessToken: FakeToken.googleAccess + "-a"))
        let b = try await f.store.add(provider: .antigravity, email: "b@example.com",
                                     credential: AccountCredential(accessToken: FakeToken.googleAccess + "-b"))
        await h.start()
        h.model.rotation.stop()
        await h.stopPolling()
        let firstA = try XCTUnwrap(h.model.statuses[a.id])
        let firstB = try XCTUnwrap(h.model.statuses[b.id])
        XCTAssertEqual(firstA.status.windows.first?.usedPercent, 0)
        XCTAssertEqual(firstB.status.windows.first?.usedPercent, 0)
        await f.clock.advance(by: 60)
        h.model.refreshAll()
        await f.waitForCycles(2, on: scheduler)
        await h.waitForStatus("changed inventory reaches model") {
            $0[a.id]?.status.windows.first?.usedPercent == 100 && $0[b.id]?.status.windows.first(where: { $0.label == "Frontier Model" })?.usedPercent == 25
        }
        let changed = try XCTUnwrap(h.model.statuses[a.id])
        XCTAssertEqual(changed.status.windows.first?.durationSeconds, 0)
        XCTAssertEqual(changed.status.windows.filter { $0.label == "Partner Pool" }.map(\.usedPercent), [0, 0])
        let decoded = try StatusCachePersistence.decode(StatusCachePersistence.encode([a.id: changed]))
        let restored = try XCTUnwrap(decoded[a.id])
        XCTAssertEqual(restored.lastGoodWindows, changed.status.windows)
        XCTAssertEqual(Formatting.longLabel(for: try XCTUnwrap(restored.status.windows.first)), "Frontier Model")
        let bar = Formatting.barLabel(account: a, index: 1, cached: restored, now: f.clock.now())
        XCTAssertTrue(bar.segments.first?.text.contains("0%") == true)
        let requests = await client.requests
        XCTAssertEqual(requests.filter { $0.url == AntigravityEndpoints.loadCodeAssist }.count, 2)
        XCTAssertEqual(requests.filter { $0.url == AntigravityEndpoints.quotaSummary }.count, 4)
        XCTAssertEqual(requests.filter { $0.url == AntigravityEndpoints.availableModels }.count, 4)
        XCTAssertTrue(requests.allSatisfy { [AntigravityEndpoints.loadCodeAssist, AntigravityEndpoints.quotaSummary, AntigravityEndpoints.availableModels].contains($0.url) })
        await h.cleanUp()
    }

    func testExpiredCredentialRotatesBeforePairedReadsAndInventory401NeedsLogin() async throws {
        for retryCode in [200, 401] {
            let f = PollingFixture(settings: PollSettings(stagger: 0), refreshingTokens: true)
            let rotated = FakeToken.googleAccess + "-rotated"
            let client = AuthMockHTTPClient(responses: [
                AuthTestSupport.json("{\"access_token\":\"\(rotated)\",\"refresh_token\":\"\(FakeToken.googleRefresh)-rotated\",\"expires_in\":3600}"),
                AuthTestSupport.json("{}"), AuthTestSupport.json(AntigravityLiveQuotaTests.summary),
                AuthTestSupport.json(retryCode, AntigravityLiveQuotaTests.inventory),
            ])
            let provider = AntigravityProvider(client: client, now: { f.clock.now() })
            let scheduler = PollScheduler(store: f.store, providers: [.antigravity: provider], resolver: f.resolver,
                                          cache: f.cache, settings: f.settings, clock: f.clock)
            let h = ModelHarness(fixture: f, scheduler: scheduler, identity: .current)
            let a = try await f.store.add(provider: .antigravity, email: "a@example.com",
                                         credential: AccountCredential(accessToken: FakeToken.googleAccess,
                                                                       refreshToken: FakeToken.googleRefresh,
                                                                       expiresAt: f.clock.now().addingTimeInterval(-1)))
            await h.start()
            h.model.rotation.stop()
            await h.stopPolling()
            XCTAssertEqual(h.model.statuses[a.id]?.status.state, retryCode == 200 ? .ok : .needsLogin)
            XCTAssertEqual(client.requests.map(\.url), [AntigravityEndpoints.tokenURL, AntigravityEndpoints.loadCodeAssist,
                                                        AntigravityEndpoints.quotaSummary, AntigravityEndpoints.availableModels])
            if client.requests.count == 4 {
                XCTAssertEqual(client.requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer " + rotated)
                XCTAssertEqual(client.requests[3].value(forHTTPHeaderField: "Authorization"), "Bearer " + rotated)
            }
            let saved = try await f.store.credential(for: a.id)
            XCTAssertEqual(saved?.accessToken, rotated)
            await h.cleanUp()
        }
    }

    func testInventoryFailuresPreserveLastGoodAndHonorSchedulerBackoff() async throws {
        for code in [0, 401, 429, 500, 200] {
            let f = PollingFixture(settings: PollSettings(stagger: 0))
            let client = InventorySequenceClient()
            let provider = AntigravityProvider(client: client, now: { f.clock.now() })
            let scheduler = PollScheduler(store: f.store, providers: [.antigravity: provider], resolver: f.resolver,
                                          cache: f.cache, settings: f.settings, clock: f.clock)
            let h = ModelHarness(fixture: f, scheduler: scheduler, identity: .current)
            let account = try await f.store.add(provider: .antigravity, email: "a@example.com",
                                                credential: AccountCredential(accessToken: FakeToken.googleAccess))
            await h.start()
            h.model.rotation.stop()
            await h.stopPolling()
            let first = try XCTUnwrap(h.model.statuses[account.id])
            await client.failInventory(code)
            await f.clock.advance(by: 60)
            h.model.refreshAll()
            await f.waitForCycles(2, on: scheduler)
            await h.waitForStatus("inventory failure is not summary-only success") { $0[account.id]?.status.state != .ok }
            let failed = try XCTUnwrap(h.model.statuses[account.id])
            XCTAssertEqual(failed.status.windows, first.status.windows)
            XCTAssertEqual(failed.status.fetchedAt, first.status.fetchedAt)
            if code == 401 { XCTAssertEqual(failed.status.state, .needsLogin) }
            if code == 429 {
                guard case .rateLimited = failed.status.state else { XCTFail("Expected Retry-After"); await h.cleanUp(); continue }
                XCTAssertEqual(failed.nextAttemptAt, f.clock.now().addingTimeInterval(120))
            }
            if code != 401 {
                XCTAssertNotNil(failed.nextAttemptAt)
                let count = await client.requests.count
                h.model.refreshAll()
                await f.waitForCycles(3, on: scheduler)
                let after = await client.requests.count
                XCTAssertEqual(after, count, "Refresh must not bypass backoff")
            }
            await h.cleanUp()
        }
    }
}

private actor InventorySequenceClient: HTTPClient {
    private var reads: [String: Int] = [:]
    private var failureCode: Int?
    private(set) var requests: [URLRequest] = []
    func failInventory(_ code: Int) { failureCode = code }

    func send(_ request: URLRequest, maxBodyBytes: Int) async throws -> HTTPResponse {
        requests.append(request)
        switch request.url {
        case AntigravityEndpoints.loadCodeAssist:
            return AuthTestSupport.json(#"{"cloudaicompanionProject":"synthetic-project"}"#)
        case AntigravityEndpoints.quotaSummary:
            return AuthTestSupport.json(AntigravityLiveQuotaTests.summary)
        case AntigravityEndpoints.availableModels:
            if let failureCode {
                if failureCode == 0 { throw UsageError.transport(URLError(.notConnectedToInternet)) }
                return HTTPResponse(statusCode: failureCode, headers: ["retry-after": "120"], body: Data("{}".utf8))
            }
            let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
            let count = reads[token, default: 0]
            reads[token] = count + 1
            let fraction = count == 0 ? #""remainingFraction":1,"# : (token.hasSuffix("-b") ? #""remainingFraction":0.75,"# : "")
            return AuthTestSupport.json("{\"models\":{\"frontier\":{\"displayName\":\"Frontier Model\",\"quotaInfo\":{\(fraction)\"resetTime\":\"2026-12-08T00:00:00Z\"}}}}")
        default:
            throw UsageError.invalidResponse("Unexpected request; no prompt or spend allowed")
        }
    }
}
