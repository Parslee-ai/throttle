import XCTest
@testable import Throttle

final class AntigravityUsageParserTests: XCTestCase {
    func testParsesMultiGroupSummaryFixture() throws {
        let data = try TestFixtures.data("antigravity-quota-summary")
        let windows = try AntigravityUsageParser.parseSummary(data)

        XCTAssertEqual(windows.map(\.key), [
            "scoped:Primary Models:5h",
            "scoped:Primary Models:7d",
            "scoped:Partner Models:5h",
            "scoped:Partner Models:7d",
        ])
        XCTAssertEqual(windows[0].label, "Primary Models")
        XCTAssertEqual(windows[0].usedPercent, 28, accuracy: 0.01)
        XCTAssertEqual(windows[0].durationSeconds, 18_000)
        XCTAssertNotNil(windows[0].resetsAt)

        XCTAssertEqual(windows[1].label, "Primary Models")
        XCTAssertEqual(windows[1].usedPercent, 55, accuracy: 0.01)
        XCTAssertEqual(windows[1].durationSeconds, 604_800)

        XCTAssertTrue(windows[2].isModelScoped)
        XCTAssertEqual(windows[2].label, "Partner Models")
        XCTAssertEqual(windows[2].usedPercent, 10, accuracy: 0.01)

        XCTAssertTrue(windows[3].isModelScoped)
        XCTAssertEqual(windows[3].label, "Partner Models")
        XCTAssertEqual(windows[3].usedPercent, 40, accuracy: 0.01)
    }

    func testParsesSingleBucketExtraGroupAsModelScopedWindow() throws {
        let json = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Core",
                "buckets": [
                  {"window": "7d", "remainingFraction": 0.8}
                ]
              },
              {
                "displayName": "Frontier Model",
                "buckets": [
                  {"window": "7d", "remainingFraction": 0.5, "resetTime": "2026-12-07T00:00:00Z"}
                ]
              }
            ]
          }
        }
        """
        let windows = try AntigravityUsageParser.parseSummary(Data(json.utf8))
        XCTAssertEqual(windows.map(\.key), ["scoped:Core:7d", "scoped:Frontier Model:7d"])
        XCTAssertTrue(windows[1].isModelScoped)
        XCTAssertEqual(windows[1].label, "Frontier Model")
        XCTAssertEqual(windows[1].usedPercent, 50, accuracy: 0.01)
    }

    func testParsesSnakeCaseTopLevelBucketsAndSkipsDisabled() throws {
        let json = """
        {
          "buckets": [
            {"bucket_id": "b1", "window": "5 hours", "remaining_fraction": 0.9, "reset_time": "2026-12-01T12:00:00Z"},
            {"bucket_id": "b2", "window": "7d", "remaining_fraction": 0.1, "disabled": true},
            {"bucket_id": "b3", "window": "24h", "remaining_fraction": 1.0, "reset_time": null}
          ]
        }
        """
        let windows = try AntigravityUsageParser.parseSummary(Data(json.utf8))
        XCTAssertEqual(windows.map(\.key), ["5h", "1d"])
        XCTAssertEqual(windows[0].usedPercent, 10, accuracy: 0.01)
        XCTAssertEqual(windows[1].usedPercent, 0, accuracy: 0.01)
        XCTAssertNil(windows[1].resetsAt)
    }

    func testParsesAvailableModelsFallbackFixture() throws {
        let data = try TestFixtures.data("antigravity-available-models")
        let windows = try AntigravityUsageParser.parseAvailableModels(data)

        XCTAssertEqual(windows.map(\.key), ["scoped:Alpha Pro", "scoped:Beta Flash"])
        XCTAssertEqual(windows[0].usedPercent, 20, accuracy: 0.01)
        XCTAssertEqual(windows[0].durationSeconds, 0)
        XCTAssertEqual(windows[1].usedPercent, 65, accuracy: 0.01)
        XCTAssertEqual(windows[1].durationSeconds, 0)
    }

    func testDurationParsingCoversCommonAndCustomUnits() {
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("5h"), 18_000)
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("5 hours"), 18_000)
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("18000s"), 18_000)
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("7d"), 604_800)
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("1w"), 604_800)
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("weekly"), 604_800)
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("daily"), 86_400)
        XCTAssertEqual(AntigravityUsageParser.parseWindowDuration("3 days"), 259_200)
        XCTAssertNil(AntigravityUsageParser.parseWindowDuration(""))
        XCTAssertNil(AntigravityUsageParser.parseWindowDuration("unknown"))
        XCTAssertNil(AntigravityUsageParser.parseWindowDuration("-5h"))
    }

    func testRejectsMalformedOrEmptyPayloads() {
        XCTAssertThrowsError(try AntigravityUsageParser.parseSummary(Data("not json".utf8)))
        XCTAssertThrowsError(try AntigravityUsageParser.parseSummary(Data("[]".utf8)))
        XCTAssertThrowsError(try AntigravityUsageParser.parseSummary(Data("{}".utf8)))
        XCTAssertThrowsError(try AntigravityUsageParser.parseSummary(Data(#"{"buckets":[{"remainingFraction":1.5}]}"#.utf8)))
        XCTAssertThrowsError(try AntigravityUsageParser.parseSummary(Data(#"{"buckets":[{"remainingFraction":true}]}"#.utf8)))
        XCTAssertThrowsError(try AntigravityUsageParser.parseAvailableModels(Data(#"{"models":{}}"#.utf8)))
    }

    func testCapsWindowsAtMaxWindows() throws {
        var models: [String: Any] = [:]
        for i in 1...18 {
            models[String(format: "model-%02d", i)] = [
                "displayName": "Model \(i)",
                "quotaInfo": ["remainingFraction": 0.5],
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: ["models": models])
        let windows = try AntigravityUsageParser.parseAvailableModels(data)
        XCTAssertEqual(windows.count, AntigravityUsageParser.maxWindows)
    }
}
