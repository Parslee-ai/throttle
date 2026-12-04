import XCTest
@testable import Throttle

@MainActor
final class AntigravityRefreshModelTests: XCTestCase {
    func testRefreshFailuresKeepLastGoodReadingAndRespectBackoff() async throws {
        for code in [0, 401, 429, 500] {
            let f = PollingFixture(settings: PollSettings(stagger: 0))
            let client = try SummarySequenceClient()
            let provider = AntigravityProvider(client: client, now: { f.clock.now() })
            let scheduler = PollScheduler(store: f.store, providers: [.antigravity: provider], resolver: f.resolver,
                                          cache: f.cache, settings: f.settings, clock: f.clock)
            let h = ModelHarness(fixture: f, scheduler: scheduler, identity: .current)
            let a = try await f.store.add(provider: .antigravity, email: "a@example.com",
                                         credential: AccountCredential(accessToken: FakeToken.googleAccess))
            await h.start()
            h.model.rotation.stop()
            await h.stopPolling()
            let first = try XCTUnwrap(h.model.statuses[a.id]?.status)
            await client.failSummary(code: code)
            await f.clock.advance(by: 60)
            h.model.refreshAll()
            await f.waitForCycles(2, on: scheduler)
            await h.waitForStatus("failed refresh published") { $0[a.id]?.status.state != .ok }
            let failed = try XCTUnwrap(h.model.statuses[a.id])
            XCTAssertEqual(failed.status.windows, first.windows)
            XCTAssertEqual(failed.status.fetchedAt, first.fetchedAt)
            if code == 401 { XCTAssertEqual(failed.status.state, .needsLogin) }
            if code == 429 {
                guard case .rateLimited = failed.status.state else {
                    XCTFail("429 must remain visibly rate limited")
                    await h.cleanUp()
                    continue
                }
            } else {
                XCTAssertTrue(failed.isStale)
            }
            if code != 401 {
                XCTAssertNotNil(failed.nextAttemptAt)
                let count = await client.requests.count
                h.model.refreshAll()
                await f.waitForCycles(3, on: scheduler)
                let after = await client.requests.count
                XCTAssertEqual(after, count, "Refresh cannot bypass provider/account backoff")
            }
            await h.cleanUp()
        }
    }

    func testRefreshPublishesChangedSummariesForTwoAccountsWithoutSpending() async throws {
        let f = PollingFixture(settings: PollSettings(stagger: 0))
        let client = try SummarySequenceClient()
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
        let firstA = try XCTUnwrap(h.model.statuses[a.id]?.status)
        let firstB = try XCTUnwrap(h.model.statuses[b.id]?.status)
        XCTAssertEqual(firstA.windows.first { $0.key == "scoped:Primary Models:5h" }?.usedPercent ?? -1, 28, accuracy: 0.001)
        XCTAssertEqual(firstB.windows.first { $0.key == "scoped:Primary Models:5h" }?.usedPercent ?? -1, 45, accuracy: 0.001)

        await f.clock.advance(by: 60)
        h.model.refresh(a)
        await f.waitForCycles(2, on: scheduler)
        await h.waitForStatus("changed summaries reach both model rows") {
            ($0[a.id]?.status.fetchedAt ?? .distantPast) > firstA.fetchedAt &&
            ($0[b.id]?.status.fetchedAt ?? .distantPast) > firstB.fetchedAt
        }
        let secondA = try XCTUnwrap(h.model.statuses[a.id]?.status)
        let secondB = try XCTUnwrap(h.model.statuses[b.id]?.status)
        XCTAssertEqual(secondA.windows.first { $0.key == "scoped:Primary Models:5h" }?.usedPercent ?? -1, 69, accuracy: 0.001)
        XCTAssertEqual(secondB.windows.first { $0.key == "scoped:Primary Models:5h" }?.usedPercent ?? -1, 82, accuracy: 0.001)
        XCTAssertEqual(secondA.windows.first { $0.key == "scoped:Primary Models:5h" }?.resetsAt, firstA.windows.first { $0.key == "scoped:Primary Models:5h" }?.resetsAt?.addingTimeInterval(3600))
        XCTAssertEqual(secondB.windows.first { $0.key == "scoped:Primary Models:5h" }?.resetsAt, firstB.windows.first { $0.key == "scoped:Primary Models:5h" }?.resetsAt?.addingTimeInterval(7200))
        XCTAssertEqual(secondA.fetchedAt, f.clock.now())
        XCTAssertEqual(secondB.fetchedAt, f.clock.now())
        let requests = await client.requests
        XCTAssertEqual(requests.filter { $0.url == AntigravityEndpoints.loadCodeAssist }.count, 2)
        XCTAssertEqual(requests.filter { $0.url == AntigravityEndpoints.quotaSummary }.count, 4)
        XCTAssertTrue(requests.allSatisfy { [AntigravityEndpoints.loadCodeAssist, AntigravityEndpoints.quotaSummary, AntigravityEndpoints.availableModels].contains($0.url) })
        await h.cleanUp()
    }
}

private actor SummarySequenceClient: HTTPClient {
    private let profile: Data
    private let summary: String
    private var reads: [String: Int] = [:]
    private var failureCode: Int?
    private(set) var requests: [URLRequest] = []

    func failSummary(code: Int) { failureCode = code }

    init() throws {
        profile = try TestFixtures.data("antigravity-load-code-assist")
        summary = String(decoding: try TestFixtures.data("antigravity-quota-summary"), as: UTF8.self)
    }

    func send(_ request: URLRequest, maxBodyBytes: Int) async throws -> HTTPResponse {
        requests.append(request)
        if request.url == AntigravityEndpoints.loadCodeAssist {
            return HTTPResponse(statusCode: 200, headers: [:], body: profile)
        }
        if request.url == AntigravityEndpoints.availableModels {
            return HTTPResponse(statusCode: 200, headers: [:], body: try TestFixtures.data("antigravity-available-models"))
        }
        guard request.url == AntigravityEndpoints.quotaSummary else {
            throw UsageError.invalidResponse("unexpected request")
        }
        if let failureCode {
            if failureCode == 0 { throw UsageError.transport(URLError(.notConnectedToInternet)) }
            return HTTPResponse(statusCode: failureCode, headers: ["retry-after": "120"], body: Data())
        }
        let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let number = reads[token, default: 0]
        reads[token] = number + 1
        let isB = token.hasSuffix("-b")
        let remaining = number == 0 ? (isB ? "0.55" : "0.72") : (isB ? "0.18" : "0.31")
        let reset = number == 0 ? "2026-12-01T21:00:00Z" : (isB ? "2026-12-01T23:00:00Z" : "2026-12-01T22:00:00Z")
        let body = summary.replacingOccurrences(of: "0.72", with: remaining)
            .replacingOccurrences(of: "2026-12-01T21:00:00Z", with: reset)
        return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
    }
}
