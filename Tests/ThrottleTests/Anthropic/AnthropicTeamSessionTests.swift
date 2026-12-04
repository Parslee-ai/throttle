import XCTest
@testable import Throttle

/// Synthetic profile pairs establish the narrow policy, not live entitlement.
final class AnthropicTeamSessionTests: XCTestCase {
    private var credential: AccountCredential {
        AccountCredential(accessToken: FakeToken.googleAccess, scopes: ["user:inference"])
    }
    private func profile(_ type: String?, _ tier: String?) -> HTTPResponse {
        let organization = ["organization_type": type, "rate_limit_tier": tier].compactMapValues { $0 }
        return HTTPResponse(statusCode: 200, headers: [:], body: try! JSONSerialization.data(withJSONObject: ["organization": organization]))
    }
    private func usage(legacy: Bool, sessionOnly: Bool = false, percent: String = "42", reset: String = #""2027-01-15T12:00:00Z""#) -> HTTPResponse {
        let text: String
        if legacy {
            text = "{\"five_hour\":{\"utilization\":\(percent),\"resets_at\":\(reset)}\(sessionOnly ? "" : ",\"seven_day\":{\"utilization\":23}")}"
        } else {
            text = "{\"limits\":[{\"kind\":\"session\",\"percent\":\(percent),\"resets_at\":\(reset)}\(sessionOnly ? "" : ",{\"kind\":\"weekly_all\",\"percent\":23}")]}"
        }
        return AuthTestSupport.json(text)
    }
    private func account() -> Account {
        Account(provider: .anthropic, email: "synthetic@example.com", sortIndex: 0)
    }

    func testPlanMatrixAdmitsOnlyTeam5xInBothShapes() async throws {
        let plans: [(String?, String?, Bool)] = [
            ("claude_team", "default_claude_team_5x", true),
            (" CLAUDE_TEAM ", "default_claude_team_5x", true),
            ("claude_max", "default_claude_max_5x", false),
            ("claude_max", "default_claude_max_20x", false),
            ("claude_pro", "default_claude_pro_5x", false),
            ("claude_team", nil, false), ("claude_team", "default_claude_team_20x", false),
            (nil, "default_claude_team_5x", false), (nil, nil, false),
        ]
        for legacy in [false, true] {
            for (type, tier, eligible) in plans {
                let client = AuthMockHTTPClient(responses: [usage(legacy: legacy), profile(type, tier)])
                let provider = AnthropicProvider(client: client)
                let result = try await provider.fetchStatus(account: account(), credential: credential)
                XCTAssertEqual(result.windows.map(\.key), eligible ? ["5h", "7d"] : ["7d"], "\(type ?? "nil") / \(tier ?? "nil") legacy=\(legacy)")
                if eligible {
                    XCTAssertEqual(result.windows.first?.usedPercent, 42)
                    XCTAssertEqual(result.windows.first?.durationSeconds, 18_000)
                    XCTAssertEqual(result.windows.first?.label, UsageWindow.label(forDurationSeconds: 18_000))
                }
            }
        }
    }

    func testSessionOnlyAndZeroWithNilResetAreUsableForTeam5x() async throws {
        for legacy in [false, true] {
            for reset in ["null", #""2027-01-15T12:00:00Z""#] {
                let client = AuthMockHTTPClient(responses: [usage(legacy: legacy, sessionOnly: true, percent: "0", reset: reset), profile("claude_team", "default_claude_team_5x")])
                let result = try await AnthropicProvider(client: client).fetchStatus(account: account(), credential: credential)
                XCTAssertEqual(result.windows.map(\.key), ["5h"])
                XCTAssertEqual(result.windows.first?.usedPercent, 0)
            }
        }
    }

    func testMalformedSessionAndRefusedProfilePreserveWeekly() async throws {
        for legacy in [false, true] {
            for (percent, reset) in [("true", "null"), ("101", "null"), (#""bad""#, "null"), ("12", #""bad-date""#)] {
                let client = AuthMockHTTPClient(responses: [usage(legacy: legacy, percent: percent, reset: reset), profile("claude_team", "default_claude_team_5x")])
                let result = try await AnthropicProvider(client: client).fetchStatus(account: account(), credential: credential)
                XCTAssertEqual(result.windows.map(\.key), ["7d"])
            }
            let client = AuthMockHTTPClient(responses: [usage(legacy: legacy), AuthTestSupport.json(403, "{}"), usage(legacy: legacy)])
            let provider = AnthropicProvider(client: client)
            let a = account()
            for _ in 0..<2 {
                let result = try await provider.fetchStatus(account: a, credential: credential)
                XCTAssertEqual(result.windows.map(\.key), ["7d"])
            }
            XCTAssertEqual(client.requests.count, 3, "refusal hold still applies")
        }
    }

    func testEligibilityCacheIsPerAccountAndSignInInvalidatesIt() async throws {
        let client = AuthMockHTTPClient(responses: [
            usage(legacy: false), profile("claude_team", "default_claude_team_5x"),
            usage(legacy: false), profile("claude_max", "default_claude_max_5x"),
            usage(legacy: false),
            usage(legacy: false), profile("claude_max", "default_claude_max_20x"),
        ])
        let provider = AnthropicProvider(client: client)
        let team = account(), max = account()
        let first = try await provider.fetchStatus(account: team, credential: credential)
        let other = try await provider.fetchStatus(account: max, credential: credential)
        let cached = try await provider.fetchStatus(account: team, credential: credential)
        XCTAssertEqual(first.windows.map(\.key), ["5h", "7d"])
        XCTAssertEqual(other.windows.map(\.key), ["7d"])
        XCTAssertEqual(cached.windows.map(\.key), ["5h", "7d"])
        await provider.accountDidSignIn(team.id)
        let changed = try await provider.fetchStatus(account: team, credential: credential)
        XCTAssertEqual(changed.windows.map(\.key), ["7d"])
        XCTAssertEqual(client.requests.count, 7)
    }
}
