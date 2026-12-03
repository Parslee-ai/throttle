import XCTest
@testable import Throttle

@MainActor
final class ResetAccountOrderTests: XCTestCase {
    func testEarliestResetIncludesCollapsedLanesAndKeepsProviderGroups() {
        let a = UIFixtures.account("a@example.com", sortIndex: 0)
        let b = UIFixtures.account("b@example.com", sortIndex: 1)
        let c = UIFixtures.account("c@example.com", provider: .openai, sortIndex: 2)
        let d = UIFixtures.account("d@example.com", provider: .antigravity, sortIndex: 3)
        let list = [a, b, c, d]
        let statuses = [
            a.id: UIFixtures.cached(for: a, windows: [window(500)]),
            b.id: UIFixtures.cached(for: b, windows: [window(900), window(100, key: "lane:secondary")]),
            c.id: UIFixtures.cached(for: c, windows: [window(-1000)]),
            d.id: UIFixtures.cached(for: d, windows: [window(-2000)])
        ]
        for (mode, expected) in [(AccountOrder.Mode.earliestReset, [b.id, a.id, c.id, d.id]),
                                 (.latestReset, [a.id, b.id, c.id, d.id])] {
            XCTAssertEqual(AccountOrder.grouped(list, mode: mode, statuses: statuses).map(\.id), expected)
        }
    }

    func testUnknownsTiesAndManualRestoration() {
        let accounts = (0..<5).map { UIFixtures.account("a\($0)@example.com", sortIndex: $0) }
        let statuses = [
            accounts[0].id: UIFixtures.cached(for: accounts[0], windows: [window(nil)]),
            accounts[1].id: UIFixtures.cached(for: accounts[1], windows: [window(500)]),
            accounts[2].id: UIFixtures.cached(for: accounts[2], windows: [window(500)]),
            accounts[3].id: UIFixtures.cached(for: accounts[3], windows: [])
        ]
        for mode in [AccountOrder.Mode.earliestReset, .latestReset] {
            let automatic = AccountOrder.grouped(accounts.reversed(), mode: mode, statuses: statuses)
            XCTAssertEqual(automatic.map(\.id), [1, 2, 0, 3, 4].map { accounts[$0].id })
            XCTAssertEqual(AccountOrder.grouped(automatic).map(\.id), accounts.map(\.id))
            XCTAssertEqual(AccountOrder.grouped(accounts, mode: mode).map(\.id), accounts.map(\.id))
        }
    }

    func testStaleFallbackAndElapsedDatesCountAsDisplayed() {
        let accounts = (0..<4).map { UIFixtures.account("a\($0)@example.com", sortIndex: $0) }
        var fallback = UIFixtures.cached(for: accounts[1], windows: [], state: .needsLogin, isStale: true)
        fallback.lastGoodWindows = [window(-200), window(-400, key: "lane:secondary")]
        var current = UIFixtures.cached(for: accounts[2], windows: [window(100)])
        current.lastGoodWindows = [window(-1000)] // Nonempty current windows win over fallback.
        let statuses = [
            accounts[0].id: UIFixtures.cached(for: accounts[0], windows: [window(-300)]),
            accounts[1].id: fallback,
            accounts[2].id: current,
            accounts[3].id: UIFixtures.cached(for: accounts[3], windows: [window(nil), window(200)])
        ]
        for (mode, indices) in [(AccountOrder.Mode.earliestReset, [1, 0, 2, 3]),
                                (.latestReset, [3, 2, 0, 1])] {
            XCTAssertEqual(AccountOrder.grouped(accounts, mode: mode, statuses: statuses).map(\.id),
                           indices.map { accounts[$0].id })
        }
        XCTAssertEqual(Formatting.windows(of: fallback), fallback.displayWindows)
    }

    func testPopupNumberingAndRotationUseAutomaticOrder() {
        let a = UIFixtures.account("a@example.com", sortIndex: 0)
        let b = UIFixtures.account("b@example.com", sortIndex: 1)
        let statuses = [a.id: UIFixtures.cached(for: a, windows: [window(900)]),
                        b.id: UIFixtures.cached(for: b, windows: [window(100)])]
        for (mode, expected) in [(AccountOrder.Mode.earliestReset, [b.id, a.id]),
                                 (.latestReset, [a.id, b.id])] {
            let ordered = AccountOrder.grouped([a, b], mode: mode, statuses: statuses)
            let popup = AccountOrder.sections(ordered, mode: mode, statuses: statuses).flatMap(\.entries)
            let rotation = RotationController(accounts: ordered)
            XCTAssertEqual(popup.map(\.id), expected)
            for entry in popup {
                XCTAssertEqual(rotation.current?.id, entry.id)
                XCTAssertEqual(rotation.currentNumber, entry.number)
                XCTAssertEqual(AccountOrder.number(of: entry.id, in: ordered, mode: mode, statuses: statuses), entry.number)
                rotation.tick()
            }
        }
    }

    func testBothDirectionsKeepUnknownsLastAndTiesInSavedOrder() {
        let accounts = (0..<6).map { UIFixtures.account("a\($0)@example.com", sortIndex: $0) }
        let statuses = [
            accounts[0].id: UIFixtures.cached(for: accounts[0], windows: [window(nil)]),
            accounts[1].id: UIFixtures.cached(for: accounts[1], windows: [window(100)]),
            accounts[2].id: UIFixtures.cached(for: accounts[2], windows: [window(500)]),
            accounts[3].id: UIFixtures.cached(for: accounts[3], windows: [window(100)]),
            accounts[4].id: UIFixtures.cached(for: accounts[4], windows: [])
        ]
        for (mode, indices) in [(AccountOrder.Mode.earliestReset, [1, 3, 2, 0, 4, 5]),
                                (.latestReset, [2, 1, 3, 0, 4, 5])] {
            for shift in accounts.indices {
                let input = Array(accounts[shift...]) + Array(accounts[..<shift])
                XCTAssertEqual(AccountOrder.grouped(input, mode: mode, statuses: statuses).map(\.id),
                               indices.map { accounts[$0].id })
            }
        }
    }

    private func window(_ offset: TimeInterval?, key: String = "7d") -> UsageWindow {
        UIFixtures.window(key, label: key, used: 20, resetsIn: offset)
    }
}
