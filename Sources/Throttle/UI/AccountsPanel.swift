import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What the account list can ask its owner to do, per account.
struct AccountsPanelActions {
    var refresh: @MainActor (Account) -> Void = { _ in }
    var retryStatusCheck: @MainActor (Account) -> Void = { _ in }
    var reLogin: @MainActor (Account) -> Void = { _ in }
    var moveUp: @MainActor (Account) -> Void = { _ in }
    var moveDown: @MainActor (Account) -> Void = { _ in }
    /// A drag inside one provider section, in `onMove` terms for that
    /// section's rows.
    var moveInSection: @MainActor (Provider, IndexSet, Int) -> Void = { _, _, _ in }
    var rename: @MainActor (Account, String) -> Void = { _, _ in }
    var remove: @MainActor (Account) -> Void = { _ in }
    /// Asks for the reset confirmation for the account.
    var useReset: @MainActor (Account) -> Void = { _ in }
    var dismissResetNotice: @MainActor (Account) -> Void = { _ in }
}

/// Every account, one section per provider, drawn from plain data: the
/// accounts, their cached statuses, their plans, and the time. `DetailWindow`
/// feeds it from `AppModel`; the snapshot test feeds it fixtures.
///
/// Uses an eager `VStack` inside `ScrollView` rather than a lazy `List`:
/// macOS `List` (`NSTableView`) assigns offscreen rows a collapsed estimated
/// height (`defaultMinListRowHeight`), which caused newly added rows at the
/// bottom (past `PopupMetrics.maxListHeight`) to sit offscreen at 1 pt even
/// when scrolled to the bottom. Throttle tracks at most a few dozen accounts,
/// so eager layout gives the scroll view the exact document height on the first
/// frame while rows stay reorderable within their section (ISC-92).
struct AccountsPanel: View {
    let accounts: [Account]
    let statuses: [UUID: CachedStatus]
    let planLabels: [UUID: String]
    let now: Date
    var actions = AccountsPanelActions()
    var accountOrder: AccountOrder.Mode = .manual
    /// Accounts with a reset running.
    var resetsInFlight: Set<UUID> = []
    /// Each account's reset message, if one is showing.
    var resetNotices: [UUID: ResetNotice] = [:]
    /// What an unsettled reset attempt leaves each account to offer.
    var resetGates: [UUID: ResetGate] = [:]

    @State private var contentHeight: CGFloat?
    @State private var dropTarget: DropTarget?

    private var sections: [AccountOrder.Section] { AccountOrder.sections(accounts, mode: accountOrder, statuses: statuses) }

    /// Per-launch nonce prefix on the drag pasteboard payload so external text
    /// drags from other apps can never target or highlight account rows.
    private static let dragPrefix = "throttle-account-row:\(UUID().uuidString):"

    struct DropTarget: Equatable {
        enum Edge: Equatable { case top, bottom }
        let entryID: UUID
        let edge: Edge
    }

    struct DropPlan: Equatable {
        let from: Int
        let destination: Int
        let edge: DropTarget.Edge
    }

    /// Computes the `onMove` indices and visual insertion edge for dragging
    /// `sourceID` onto `targetID` within `entries`, or `nil` for same-row or
    /// cross-section drags.
    static func dropPlan(sourceID: UUID, targetID: UUID, in entries: [AccountOrder.Entry]) -> DropPlan? {
        guard sourceID != targetID,
              let from = entries.firstIndex(where: { $0.id == sourceID }),
              let to = entries.firstIndex(where: { $0.id == targetID }) else {
            return nil
        }
        let destination = to > from ? to + 1 : to
        let edge: DropTarget.Edge = from < to ? .bottom : .top
        return DropPlan(from: from, destination: destination, edge: edge)
    }

    static func parseDragPayload(_ raw: String?, prefix: String = dragPrefix) -> UUID? {
        guard let raw, raw.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(raw.dropFirst(prefix.count)))
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(Array(sections.enumerated()), id: \.element.id) { offset, section in
                    header(for: section, isFirst: offset == 0)
                    ForEach(section.entries) { entry in
                        if accountOrder == .manual {
                            row(for: entry, in: section)
                            .onDrag {
                                NSItemProvider(object: (Self.dragPrefix + entry.id.uuidString) as NSString)
                            }
                            .onDrop(
                                of: [UTType.plainText],
                                delegate: AccountRowDropDelegate(
                                    entryID: entry.id,
                                    section: section,
                                    dragPrefix: Self.dragPrefix,
                                    dropTarget: $dropTarget,
                                    onMove: actions.moveInSection
                                )
                            )
                            .overlay(alignment: dropTarget?.entryID == entry.id && dropTarget?.edge == .bottom ? .bottom : .top) {
                                if dropTarget?.entryID == entry.id {
                                    Rectangle()
                                        .fill(Color.accentColor)
                                        .frame(height: 2)
                                        .padding(.horizontal, PopupMetrics.horizontalPadding)
                                }
                            }
                        } else {
                            row(for: entry, in: section)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
            })
        }
        .onPreferenceChange(ContentHeightKey.self) { height in
            contentHeight = height > 0 ? height : nil
        }
        .frame(height: min(contentHeight ?? estimatedHeight, PopupMetrics.maxListHeight))
    }

    // MARK: Height

    /// Used only on the very first layout pass before `GeometryReader` reports
    /// the exact eager `VStack` height.
    static let estimatedRowHeight: CGFloat = 72
    static let estimatedHeaderHeight: CGFloat = 44

    private var estimatedHeight: CGFloat {
        var total: CGFloat = 0
        for section in sections {
            total += Self.estimatedHeaderHeight
            total += CGFloat(section.entries.count) * Self.estimatedRowHeight
        }
        return max(total, 1)
    }

    // MARK: Pieces

    private func header(for section: AccountOrder.Section, isFirst: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(section.provider.displayName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
            Text("\(section.entries.count)")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 0)
        }
        .padding(.leading, PopupMetrics.horizontalPadding)
        .padding(.top, isFirst ? 14 : 14 + PopupMetrics.sectionSpacing)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func row(for entry: AccountOrder.Entry, in section: AccountOrder.Section) -> some View {
        let account = entry.account
        let isFirst = section.entries.first?.id == entry.id
        let isLast = section.entries.last?.id == entry.id
        return VStack(spacing: 0) {
            AccountRow(
                account: account,
                number: entry.number,
                cached: statuses[account.id],
                planLabel: planLabels[account.id],
                now: now,
                isFirstInSection: isFirst,
                isLastInSection: isLast,
                canReorder: accountOrder == .manual,
                actions: AccountRowActions(
                    refresh: { actions.refresh(account) },
                    retryStatusCheck: { actions.retryStatusCheck(account) },
                    reLogin: { actions.reLogin(account) },
                    moveUp: { actions.moveUp(account) },
                    moveDown: { actions.moveDown(account) },
                    rename: { actions.rename(account, $0) },
                    remove: { actions.remove(account) },
                    useReset: { actions.useReset(account) },
                    dismissResetNotice: { actions.dismissResetNotice(account) }
                ),
                isResetting: resetsInFlight.contains(account.id),
                resetNotice: resetNotices[account.id],
                resetGate: resetGates[account.id]
            )
            if !isLast {
                Rectangle()
                    .fill(Colors.divider)
                    .frame(height: 1)
                    .padding(.leading, PopupMetrics.horizontalPadding)
            }
        }
    }
}

private struct AccountRowDropDelegate: DropDelegate {
    let entryID: UUID
    let section: AccountOrder.Section
    let dragPrefix: String
    @Binding var dropTarget: AccountsPanel.DropTarget?
    let onMove: @MainActor (Provider, IndexSet, Int) -> Void

    private func currentPlan() -> AccountsPanel.DropPlan? {
        guard let sourceID = AccountsPanel.parseDragPayload(
            NSPasteboard(name: .drag).string(forType: .string),
            prefix: dragPrefix
        ) else {
            return nil
        }
        return AccountsPanel.dropPlan(sourceID: sourceID, targetID: entryID, in: section.entries)
    }

    func validateDrop(info: DropInfo) -> Bool {
        currentPlan() != nil
    }

    func dropEntered(info: DropInfo) {
        if let plan = currentPlan() {
            dropTarget = AccountsPanel.DropTarget(entryID: entryID, edge: plan.edge)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let plan = currentPlan() else {
            if dropTarget?.entryID == entryID { dropTarget = nil }
            return DropProposal(operation: .forbidden)
        }
        dropTarget = AccountsPanel.DropTarget(entryID: entryID, edge: plan.edge)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if dropTarget?.entryID == entryID {
            dropTarget = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { dropTarget = nil }
        guard let plan = currentPlan() else { return false }
        let provider = section.provider
        let move = onMove
        Task { @MainActor in
            move(provider, IndexSet(integer: plan.from), plan.destination)
        }
        return true
    }
}

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        // Sibling views inside `ScrollView` contribute `defaultValue` (0);
        // `max` keeps the single `GeometryReader`'s reported height while
        // still shrinking cleanly on every fresh layout pass.
        value = max(value, nextValue())
    }
}
