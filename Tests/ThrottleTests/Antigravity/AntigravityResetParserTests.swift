import XCTest
@testable import Throttle

final class AntigravityResetParserTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z")!

    func testParsesBankedResetsFixtureIntoKindsAndResolves() throws {
        let data = try TestFixtures.data("antigravity-quota-summary-resets")
        let parsed = AntigravityResetParser.parse(data)

        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed.grants.count, 2)

        let kinds = try XCTUnwrap(parsed.kinds(at: now))
        XCTAssertEqual(kinds.count, 2)
        XCTAssertEqual(kinds[0], ResetKind(key: .full, label: "Full reset", count: 2, reason: nil))
        XCTAssertEqual(kinds[1], ResetKind(key: .weekly, label: "7-day reset", count: 1, reason: .usableOnlyAtLimit))

        XCTAssertEqual(parsed.resolve(.full, at: now), .grant("reset-full-soon"))
        XCTAssertEqual(parsed.resolve(.weekly, at: now), .blocked(.usableOnlyAtLimit))
        XCTAssertEqual(parsed.resolve(.session, at: now), .absent)
    }

    func testNoBankedResetsYieldsAbsent() throws {
        let data = try TestFixtures.data("antigravity-quota-summary")
        let parsed = AntigravityResetParser.parse(data)
        XCTAssertEqual(parsed, .absent)
        XCTAssertNil(parsed.kinds(at: now))
    }

    func testDropsExpiredAndDuplicateResetIDsAndPicksSoonestExpiring() throws {
        let json = """
        {
          "bankedResets": [
            {"resetId": "dup", "displayLabel": "Full reset", "claimable": true, "remainingCount": 1},
            {"resetId": "dup", "displayLabel": "Full reset", "claimable": true, "remainingCount": 5},
            {"resetId": "expired", "displayLabel": "Full reset", "expireTime": "2026-11-01T00:00:00Z", "claimable": true, "remainingCount": 2},
            {"resetId": "later", "displayLabel": "Full reset", "expireTime": "2027-03-01T00:00:00Z", "claimable": true, "remainingCount": 1},
            {"resetId": "sooner", "displayLabel": "Full reset", "expireTime": "2027-01-01T00:00:00Z", "claimable": true, "remainingCount": 1}
          ]
        }
        """
        let parsed = AntigravityResetParser.parse(Data(json.utf8))
        let kinds = try XCTUnwrap(parsed.kinds(at: now))
        XCTAssertEqual(kinds.count, 1)
        XCTAssertEqual(kinds[0].count, 2)
        XCTAssertEqual(parsed.resolve(.full, at: now), .grant("sooner"))
    }

    func testNonClaimableWithoutThresholdReasonMapsToNotUsableNow() throws {
        let json = """
        {
          "bankedResets": [
            {
              "resetId": "r-unusable",
              "displayLabel": "Full reset",
              "claimable": false,
              "ineligibleReason": "QUOTA_SUMMARY_BANKED_RESET_INELIGIBLE_REASON_UNSPECIFIED",
              "remainingCount": 1
            }
          ]
        }
        """
        let parsed = AntigravityResetParser.parse(Data(json.utf8))
        let kinds = try XCTUnwrap(parsed.kinds(at: now))
        XCTAssertEqual(kinds, [ResetKind(key: .full, label: "Full reset", count: 1, reason: .notUsableNow)])
        XCTAssertEqual(parsed.resolve(.full, at: now), .blocked(.notUsableNow))
    }

    func testClaimOutcomeMapping() {
        XCTAssertEqual(
            AntigravityResetParser.claimOutcome(statusCode: 200, body: Data(#"{"quotaSummary":{}}"#.utf8)),
            .reset
        )
        XCTAssertEqual(
            AntigravityResetParser.claimOutcome(statusCode: 200, body: Data("not json".utf8)),
            .unexpected
        )
        XCTAssertEqual(
            AntigravityResetParser.claimOutcome(statusCode: 409, body: Data(#"{"error":{"status":"ALREADY_EXISTS"}}"#.utf8)),
            .reset
        )
        XCTAssertEqual(
            AntigravityResetParser.claimOutcome(
                statusCode: 400,
                body: Data(#"{"error":{"status":"FAILED_PRECONDITION","message":"usage below threshold"}}"#.utf8)
            ),
            .nothingToReset
        )
        XCTAssertEqual(
            AntigravityResetParser.claimOutcome(
                statusCode: 400,
                body: Data(#"{"error":{"status":"FAILED_PRECONDITION","message":"reset on cooldown"}}"#.utf8)
            ),
            .cooldown(until: nil)
        )
        XCTAssertEqual(
            AntigravityResetParser.claimOutcome(statusCode: 429, body: Data(#"{"error":{"status":"RESOURCE_EXHAUSTED"}}"#.utf8)),
            .noCredit
        )
        XCTAssertEqual(
            AntigravityResetParser.claimOutcome(statusCode: 404, body: Data(#"{"error":{"status":"NOT_FOUND"}}"#.utf8)),
            .notAvailable
        )
        XCTAssertNil(
            AntigravityResetParser.claimOutcome(statusCode: 503, body: Data(#"{"error":{"status":"UNAVAILABLE"}}"#.utf8))
        )
    }
}
