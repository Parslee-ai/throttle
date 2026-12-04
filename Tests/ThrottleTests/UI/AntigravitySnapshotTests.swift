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
        // Named summary pools retain their scope; repeated durations are
        // distinguished before the bar truncates the remaining named pools.
        XCTAssertEqual(barLabel.plainText, "3: PR 5h 72% / PR WK 45% / PR 5h 90% …")
    }

    /// Adding an Antigravity account onto an already-overflowing 9-account
    /// list (6 Claude + 3 Codex) must immediately grow the scroll document by
    /// the full header + row height (never collapsing offscreen rows to 1 pt),
    /// and a single scroll to the bottom must bring the entire Antigravity row
    /// into view without the document height jumping afterwards.
    func testTenAccountsScrollsToShowAntigravityRow() throws {
        let day: TimeInterval = 86_400
        let resetNow = ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z")!
        var accounts: [Account] = []
        var statuses: [UUID: CachedStatus] = [:]
        var plans: [UUID: String] = [:]

        for i in 0..<6 {
            let a = UIFixtures.account("claude-\(i)@example.com", provider: .anthropic, sortIndex: i)
            accounts.append(a)
            plans[a.id] = "max_20x"
            statuses[a.id] = UIFixtures.cached(
                for: a,
                windows: [
                    UIFixtures.window("7d", label: "Weekly", used: 100, resetsIn: 3 * day, seconds: 604_800),
                    UIFixtures.window(UsageWindow.scopedPrefix + "Fable", label: "Fable", used: 50, resetsIn: 3 * day, seconds: 604_800),
                ],
                planLabel: "max_20x",
                resetCreditsAvailable: 1,
                resetKinds: [
                    ResetKind(key: .weekly, label: "7-day reset", count: 0, reason: .noneLeft),
                    ResetKind(key: .modelRefill, label: "Fable reset", count: 1, reason: nil),
                ]
            )
        }
        for i in 0..<3 {
            let a = UIFixtures.account("codex-\(i)@example.com", provider: .openai, sortIndex: 6 + i)
            accounts.append(a)
            plans[a.id] = "pro"
            statuses[a.id] = UIFixtures.cached(
                for: a,
                windows: [UIFixtures.window("7d", label: "Weekly", used: 50, resetsIn: 5 * day, seconds: 604_800)],
                planLabel: "pro",
                resetCreditsAvailable: 2
            )
        }
        let ag = UIFixtures.account("ag-only@example.com", provider: .antigravity, sortIndex: 9)
        accounts.append(ag)
        plans[ag.id] = "AI Pro"
        statuses[ag.id] = UIFixtures.cached(
            for: ag,
            windows: [
                UIFixtures.window("5h", label: "5h", used: 0, resetsIn: nil, seconds: 18_000),
                UIFixtures.window("7d", label: "Weekly", used: 0, resetsIn: nil, seconds: 604_800),
            ],
            planLabel: "AI Pro"
        )

        final class Holder: ObservableObject {
            @Published var accounts: [Account]
            @Published var statuses: [UUID: CachedStatus]
            @Published var plans: [UUID: String]
            init(accounts: [Account], statuses: [UUID: CachedStatus], plans: [UUID: String]) {
                self.accounts = accounts
                self.statuses = statuses
                self.plans = plans
            }
        }
        struct Wrapper: View {
            @ObservedObject var holder: Holder
            let now: Date
            var body: some View {
                AccountsPanel(
                    accounts: holder.accounts,
                    statuses: holder.statuses,
                    planLabels: holder.plans,
                    now: now
                )
                .frame(width: PopupMetrics.width)
                .background(Colors.windowBackground)
            }
        }

        // Start with 9 accounts (6 Claude + 3 Codex), already taller than maxListHeight.
        let initialAccounts = Array(accounts.dropLast())
        let holder = Holder(accounts: initialAccounts, statuses: statuses, plans: plans)
        let view = Wrapper(holder: holder, now: resetNow)

        let image = try render(view, appearance: NSAppearance(named: .darkAqua)!) { hosting in
            @MainActor func findScroll(_ v: NSView) -> NSScrollView? {
                if let s = v as? NSScrollView { return s }
                for sub in v.subviews { if let s = findScroll(sub) { return s } }
                return nil
            }
            guard let scrollView = findScroll(hosting),
                  let document = scrollView.documentView else {
                XCTFail("Missing scrollView or documentView")
                return
            }
            let nineHeight = document.frame.height
            XCTAssertGreaterThan(nineHeight, PopupMetrics.maxListHeight, "9 accounts should overflow maxListHeight")

            // Dynamically append the 10th account in a new provider section.
            holder.accounts = accounts
            for _ in 0..<4 {
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            let tenHeightBeforeScroll = document.frame.height
            XCTAssertGreaterThanOrEqual(
                tenHeightBeforeScroll - nineHeight, 100,
                "Adding Antigravity section + row must immediately add full header + row height (got delta \(tenHeightBeforeScroll - nineHeight))"
            )

            // Scroll once to the bottom (handle both flipped and non-flipped document coordinates).
            let visibleHeight = scrollView.contentView.bounds.height
            let bottomY = document.isFlipped ? max(0, tenHeightBeforeScroll - visibleHeight) : 0
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottomY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()

            // Document height must stay stable after scrolling (no late expansion hiding the bottom row).
            XCTAssertEqual(document.frame.height, tenHeightBeforeScroll, accuracy: 1.0,
                           "Document height jumped after scrolling to the bottom")
        }
        try check(image, named: "popup-ten-accounts-bottom-dark")
    }
}
