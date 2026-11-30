import XCTest
@testable import Throttle

final class AntigravityProfileParserTests: XCTestCase {
    func testParsesLoadCodeAssistFixture() throws {
        let data = try TestFixtures.data("antigravity-load-code-assist")
        let profile = try XCTUnwrap(AntigravityProfileParser.parse(data))
        XCTAssertEqual(profile.projectID, "example-companion-project")
        XCTAssertEqual(profile.planLabel, "AI Pro")
        XCTAssertTrue(Formatting.isPlanShaped(try XCTUnwrap(profile.planLabel)))
    }

    func testMapsKnownTierIDsAndFallsBackToCurrentTier() throws {
        let ultra = #"{"cloudaicompanion_project":"proj-ultra","paid_tier":{"id":"g1-ultra-tier","name":"Google AI Ultra"}}"#
        let parsedUltra = try XCTUnwrap(AntigravityProfileParser.parse(Data(ultra.utf8)))
        XCTAssertEqual(parsedUltra.projectID, "proj-ultra")
        XCTAssertEqual(parsedUltra.planLabel, "AI Ultra")

        let free = #"{"currentTier":{"id":"free-tier","name":"Free"}}"#
        let parsedFree = try XCTUnwrap(AntigravityProfileParser.parse(Data(free.utf8)))
        XCTAssertNil(parsedFree.projectID)
        XCTAssertEqual(parsedFree.planLabel, "Free")

        let custom = #"{"paidTier":{"id":"unknown-tier","name":"Google AI Max"}}"#
        let parsedCustom = try XCTUnwrap(AntigravityProfileParser.parse(Data(custom.utf8)))
        XCTAssertEqual(parsedCustom.planLabel, "AI Max")
        XCTAssertTrue(Formatting.isPlanShaped(try XCTUnwrap(parsedCustom.planLabel)))
    }

    func testRejectsMalformedProjectAndNonObjectBodies() throws {
        XCTAssertNil(AntigravityProfileParser.parse(Data("not json".utf8)))
        XCTAssertNil(AntigravityProfileParser.parse(Data("[]".utf8)))

        let badProject = #"{"cloudaicompanionProject":"bad project with spaces","currentTier":{"id":"standard-tier"}}"#
        let profile = try XCTUnwrap(AntigravityProfileParser.parse(Data(badProject.utf8)))
        XCTAssertNil(profile.projectID)
        XCTAssertEqual(profile.planLabel, "Standard")
    }
}
