import AppKit
import SwiftUI
import XCTest
@testable import Throttle

/// Hosted-view renders for Antigravity rows alongside Claude and Codex,
/// covering usage windows, collapsible lanes, plan badges, banked reset kinds,
/// and the Antigravity menu bar label in both dark and light appearances.
extension PopupSnapshotTests {
    func testAllThreeProvidersRenderInDarkAndLight() throws {
        let day: TimeInterval = 86_400
        let claude = UIFixtures.account("claude-dev@example.com", provider: .anthropic, sortIndex: 0)
        let codex = UIFixtures.account("codex-main@example.com", provider: .openai, sortIndex: 1)
        let agPrimary = UIFixtures.account("ag-main@example.com", provider: .antigravity, sortIndex: 2)
        let agResets = UIFixtures.account("ag-resets@example.com", provider: .antigravity, sortIndex: 3)

        let summaryWindows = try AntigravityUsageParser.parseSummary(TestFixtures.data("antigravity-quota-summary"))
        let resetsData = try TestFixtures.data("antigravity-quota-summary-resets")
        let resetWindows = try AntigravityUsageParser.parseSummary(resetsData)
        let parsedResets = AntigravityResetParser.parse(resetsData)
        let resetNow = ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z")!
        let kinds = parsedResets.kinds(at: resetNow)

        let accounts = [claude, codex, agPrimary, agResets]
        let statuses: [UUID: CachedStatus] = [
            claude.id: UIFixtures.cached(
                for: claude,
                windows: [
                    UIFixtures.window("7d", label: "Weekly", used: 30, resetsIn: 3 * day, seconds: 604_800),
                    UIFixtures.window(UsageWindow.scopedPrefix + "Fable", label: "Fable", used: 45, resetsIn: 3 * day, seconds: 604_800),
                ],
                planLabel: "max"
            ),
            codex.id: UIFixtures.cached(
                for: codex,
                windows: [UIFixtures.window("7d", label: "Weekly", used: 50, resetsIn: 2 * day, seconds: 604_800)],
                planLabel: "pro",
                resetCreditsAvailable: 1
            ),
            agPrimary.id: UIFixtures.cached(
                for: agPrimary,
                windows: summaryWindows,
                planLabel: "AI Pro"
            ),
            agResets.id: UIFixtures.cached(
                for: agResets,
                windows: resetWindows,
                planLabel: "AI Ultra",
                resetCreditsAvailable: parsedResets.count,
                resetKinds: kinds
            ),
        ]
        let plans: [UUID: String] = [
            claude.id: "max",
            codex.id: "pro",
            agPrimary.id: "AI Pro",
            agResets.id: "AI Ultra",
        ]

        let view = AccountsPanel(
            accounts: accounts,
            statuses: statuses,
            planLabels: plans,
            now: resetNow
        )
        .frame(width: PopupMetrics.width)
        .background(Colors.windowBackground)

        for appearance in Self.appearances {
            let image = try render(view, appearance: appearance.value)
            try check(image, named: "popup-three-providers-\(appearance.name)")
        }

        // Verify the menu bar label for Antigravity uses its atom glyph and window tags.
        let barLabel = Formatting.barLabel(account: agPrimary, index: 3, cached: statuses[agPrimary.id], now: resetNow)
        XCTAssertEqual(barLabel.symbolName, "atom")
        XCTAssertEqual(barLabel.plainText, "3: 5h 72% / WK 45%")
    }
}
