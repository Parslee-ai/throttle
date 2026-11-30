import XCTest
@testable import Throttle

final class ProviderTests: XCTestCase {
    /// ISC-40 / ISC-533: three provider cases — Claude, Codex, and Antigravity.
    func testExactlyThreeProviders() {
        XCTAssertEqual(Provider.allCases, [.anthropic, .openai, .antigravity])
    }

    func testRawValuesAreStableStorageKeys() {
        XCTAssertEqual(Provider.anthropic.rawValue, "anthropic")
        XCTAssertEqual(Provider.openai.rawValue, "openai")
        XCTAssertEqual(Provider.antigravity.rawValue, "antigravity")
    }

    func testDisplayNamesAreProductNames() {
        XCTAssertEqual(Provider.anthropic.displayName, "Claude")
        XCTAssertEqual(Provider.openai.displayName, "Codex")
        XCTAssertEqual(Provider.antigravity.displayName, "Antigravity")
    }

    /// ISC-41: the "Add account" menu is built by iterating `allCases`, so every
    /// case must carry the label and glyph that menu needs. A third provider
    /// then appears in the menu with no UI edit.
    func testEveryCaseCarriesMenuMetadata() {
        for provider in Provider.allCases {
            XCTAssertFalse(provider.displayName.isEmpty, "\(provider) has no displayName")
            XCTAssertFalse(provider.symbolName.isEmpty, "\(provider) has no symbolName")
        }
        let names = Provider.allCases.map(\.displayName)
        XCTAssertEqual(Set(names).count, names.count, "displayName must be unique per provider")
    }

    func testProviderRoundTripsThroughJSON() throws {
        for provider in Provider.allCases {
            let data = try JSONEncoder().encode(provider)
            XCTAssertEqual(try JSONDecoder().decode(Provider.self, from: data), provider)
        }
    }
}
