import XCTest
@testable import Throttle

final class AntigravityLiveQuotaTests: XCTestCase {
    func testEveryNamedSummaryGroupKeepsScopeAndDistinctDurations() throws {
        let windows = try AntigravityUsageParser.parseSummary(Data(Self.summary.utf8))
        XCTAssertEqual(windows.map(\.key), ["scoped:Partner Pool:5h", "scoped:Partner Pool:7d"])
        XCTAssertTrue(windows.allSatisfy(\.isModelScoped))
        XCTAssertEqual(windows.map(\.label), ["Partner Pool", "Partner Pool"])
        XCTAssertEqual(windows.map(\.durationSeconds), [18_000, 604_800])
        XCTAssertThrowsError(try AntigravityUsageParser.parseSummary(Data(#"{"buckets":[{"window":"5h"}]}"#.utf8)), "Summary fraction is a oneof, not a proto3 scalar")
    }

    func testInventoryProto3ZeroRequiresPresentValidQuotaInfo() throws {
        let data = Data(#"{"models":{"a":{"displayName":"Empty","quotaInfo":{}},"b":{"displayName":"Zero","quotaInfo":{"remainingFraction":0}},"c":{"displayName":"Absent"},"d":{"quotaInfo":null},"e":{"quotaInfo":{"remainingFraction":null}},"f":{"quotaInfo":{"remainingFraction":true}},"g":{"quotaInfo":{"remainingFraction":-0.1}},"h":{"quotaInfo":{"remainingFraction":1.1}},"i":{"quotaInfo":{"remainingFraction":"bad"}},"j":{"quotaInfo":{"resetTime":"bad"}}}}"#.utf8)
        let windows = try AntigravityUsageParser.parseAvailableModels(data)
        XCTAssertEqual(windows.map(\.label), ["Empty", "Zero"])
        XCTAssertTrue(windows.allSatisfy { $0.usedPercent == 100 && $0.durationSeconds == 0 })
        XCTAssertEqual(Formatting.longLabel(for: windows[0]), "Empty")
        XCTAssertEqual(UsageWindow.label(forDurationSeconds: 0), "Usage")
        XCTAssertEqual(try JSONDecoder().decode([UsageWindow].self, from: JSONEncoder().encode(windows)), windows)
        let legacy = UsageWindow(key: "5h", label: "5h", usedPercent: 20, resetsAt: nil, durationSeconds: 18_000)
        XCTAssertEqual(try JSONDecoder().decode(UsageWindow.self, from: JSONEncoder().encode(legacy)), legacy)
    }

    func testAliasesDeduplicateOnlyEquivalentQuotaAndExhaustedSurvivesCap() throws {
        var models: [String: Any] = [:]
        for i in 0..<17 {
            models[String(format: "m%02d", i)] = ["displayName": "Model \(i)", "quotaInfo": ["remainingFraction": 1]]
        }
        models["z-depleted"] = ["displayName": "Depleted", "quotaInfo": ["remainingFraction": 0.0006]]
        models["alias1"] = ["displayName": "Alias", "quotaInfo": ["remainingFraction": 0.5]]
        models["alias2"] = models["alias1"]
        models["alias3"] = ["displayName": "Alias", "quotaInfo": ["remainingFraction": 0.25]]
        let windows = try AntigravityUsageParser.parseAvailableModels(JSONSerialization.data(withJSONObject: ["models": models]))
        XCTAssertEqual(windows.count, AntigravityUsageParser.maxWindows)
        XCTAssertEqual(windows.first?.label, "Depleted")
        XCTAssertEqual(Formatting.remainingPercent(used: try XCTUnwrap(windows.first).usedPercent), 0)
        XCTAssertEqual(windows.filter { $0.label == "Alias" }.count, 2)
        XCTAssertEqual(Set(windows.map(\.key)).count, windows.count)
    }

    func testPartialSummaryAlwaysReadsInventoryWithSameContextAndNoSpend() async throws {
        let client = AuthMockHTTPClient(responses: [
            AuthTestSupport.json(#"{"cloudaicompanionProject":"synthetic-project"}"#),
            AuthTestSupport.json(Self.summary), AuthTestSupport.json(Self.inventory),
        ])
        let status = try await AntigravityProvider(client: client).fetchStatus(account: Self.account, credential: Self.credential)
        XCTAssertEqual(status.windows.count, 3)
        XCTAssertEqual(status.windows.first?.label, "Frontier Model")
        XCTAssertEqual(status.windows.first?.usedPercent, 100)
        XCTAssertEqual(status.windows.first?.durationSeconds, 0)
        XCTAssertEqual(client.requests.map(\.url), [AntigravityEndpoints.loadCodeAssist, AntigravityEndpoints.quotaSummary, AntigravityEndpoints.availableModels])
        if client.requests.count == 3 {
            XCTAssertEqual(client.requests[1].httpBody, client.requests[2].httpBody)
            XCTAssertEqual(client.requests[1].value(forHTTPHeaderField: "Authorization"), client.requests[2].value(forHTTPHeaderField: "Authorization"))
        }
    }

    @MainActor
    func testMergedCapKeepsDepletedInventoryVisibleWithoutFormatterSorting() async throws {
        let buckets: [[String: Any]] = (1...12).map {
            ["window": "\($0)h", "remainingFraction": 1]
        }
        let summary = try JSONSerialization.data(withJSONObject: [
            "groups": [["displayName": "Partner Pool", "buckets": buckets]],
        ])
        let client = AuthMockHTTPClient(responses: [
            AuthTestSupport.json("{}"),
            HTTPResponse(statusCode: 200, headers: [:], body: summary),
            AuthTestSupport.json(Self.inventory),
        ])
        let account = Self.account
        let status = try await AntigravityProvider(client: client).fetchStatus(account: account, credential: Self.credential)
        XCTAssertEqual(status.windows.count, AntigravityUsageParser.maxWindows)
        XCTAssertEqual(status.windows.first?.label, "Frontier Model")
        XCTAssertEqual(Formatting.windowOrder(status.windows), status.windows)
        let cached = CachedStatus(status: status, lastGoodWindows: status.windows, isStale: false,
                                  lastAttempt: Date(), lastError: nil, nextAttemptAt: nil)
        let bar = Formatting.barLabel(account: account, index: 1, cached: cached, now: Date())
        XCTAssertEqual(bar.segments.first?.text, "FR 0%")
    }

    func testInventoryFailuresCannotPublishSummaryOnlySuccess() async throws {
        for code in [0, 401, 429, 500, 200] {
            let failure: Result<HTTPResponse, Error> = code == 0
                ? .failure(UsageError.transport(URLError(.notConnectedToInternet)))
                : .success(HTTPResponse(statusCode: code, headers: ["retry-after": "120"], body: Data("{}".utf8)))
            let client = AuthMockHTTPClient(results: [.success(AuthTestSupport.json("{}")), .success(AuthTestSupport.json(Self.summary)), failure])
            do {
                _ = try await AntigravityProvider(client: client).fetchStatus(account: Self.account, credential: Self.credential)
                XCTFail("Inventory failure \(code) must be visible")
            } catch UsageError.needsLogin { XCTAssertEqual(code, 401) }
            catch UsageError.rateLimited(let delay) { XCTAssertEqual(code, 429); XCTAssertEqual(delay, 120) }
            catch { XCTAssertTrue([0, 200, 500].contains(code)) }
        }
    }

    func testDistinctNonHourDurationsAndUnnamedTopLevelWindowsSurvive() throws {
        let json = #"{"groups":[{"displayName":"Pool","buckets":[{"window":"90m","remainingFraction":0.2},{"window":"2h","remainingFraction":0.3}]}],"buckets":[{"window":"7d","remainingFraction":0.4}]}"#
        let windows = try AntigravityUsageParser.parseSummary(Data(json.utf8))
        XCTAssertEqual(Set(windows.map(\.key)).count, 3)
        XCTAssertEqual(windows.map(\.durationSeconds), [5400, 7200, 604800])
    }

    @MainActor
    func testUnknownDurationKeepsScopeInResetConfirmationAndBarOrder() throws {
        let unknown = try XCTUnwrap(AntigravityUsageParser.parseAvailableModels(Data(Self.inventory.utf8)).first)
        let summary = try AntigravityUsageParser.parseSummary(Data(Self.summary.utf8))
        let merged = AntigravityUsageParser.bounded(summary + [unknown])
        XCTAssertEqual(Formatting.windowOrder(merged).first, unknown)
        XCTAssertEqual(ResetConfirmation.modelRefillLine(kindLabel: "Frontier Model reset", windows: summary + [unknown]),
                       "Refills Frontier Model. Other usage stays as it is.")
        XCTAssertEqual(summary.map { Formatting.longLabel(for: $0) }, ["5-hour Partner Pool", "7-day Partner Pool"])
    }

    @MainActor
    func testSameScopeDurationsStayDistinctInBarAndResetMatching() throws {
        let windows = try AntigravityUsageParser.parseSummary(Data(Self.summary.utf8))
        let account = Self.account
        let status = AccountStatus(accountID: account.id, provider: .antigravity, email: account.email,
                                   windows: windows, fetchedAt: Date(), state: .ok)
        let cached = CachedStatus(status: status, lastGoodWindows: windows, isStale: false,
                                  lastAttempt: Date(), lastError: nil, nextAttemptAt: nil)
        let bar = Formatting.barLabel(account: account, index: 1, cached: cached, now: Date())
        XCTAssertEqual(bar.segments.map(\.text), ["PR 5h 100%", "PR WK 100%"])
        XCTAssertTrue(ResetConfirmation.modelRefillLine(kindLabel: "Partner Pool reset", windows: windows).hasPrefix("Refills 7-day Partner Pool"))
    }

    func testSummaryUnavailableOrUnusableStillReadsInventory() async throws {
        for code in [200, 404, 501] {
            let client = AuthMockHTTPClient(responses: [AuthTestSupport.json("{}"), AuthTestSupport.json(code, "{}"), AuthTestSupport.json(Self.inventory)])
            let status = try await AntigravityProvider(client: client).fetchStatus(account: Self.account, credential: Self.credential)
            XCTAssertEqual(status.state, .ok)
            XCTAssertEqual(status.windows.map(\.usedPercent), [100])
            XCTAssertEqual(client.requests.last?.url, AntigravityEndpoints.availableModels)
        }
    }

    static let summary = #"{"groups":[{"displayName":"Partner Pool","buckets":[{"window":"5h","remainingFraction":1},{"window":"7d","remainingFraction":1}]}]}"#
    static let inventory = #"{"models":{"frontier":{"displayName":"Frontier Model","quotaInfo":{"resetTime":"2026-12-08T00:00:00Z"}}}}"#
    static var account: Account { Account(id: UUID(), provider: .antigravity, email: "quota@example.com", sortIndex: 0) }
    static var credential: AccountCredential { AccountCredential(accessToken: FakeToken.googleAccess) }
}
