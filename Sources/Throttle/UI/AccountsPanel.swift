import SwiftUI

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
    /// Accounts with a reset running.
    var resetsInFlight: Set<UUID> = []
    /// Each account's reset message, if one is showing.
    var resetNotices: [UUID: ResetNotice] = [:]
    /// What an unsettled reset attempt leaves each account to offer.
    var resetGates: [UUID: ResetGate] = [:]

    @State private var contentHeight: CGFloat?
    @State private var draggedAccountID: UUID?
    @State private var dropTargetID: UUID?

    private var sections: [AccountOrder.Section] { AccountOrder.sections(accounts) }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(Array(sections.enumerated()), id: \.element.id) { offset, section in
                    header(for: section, isFirst: offset == 0)
                    ForEach(section.entries) { entry in
                        row(for: entry, in: section)
                            .draggable(entry.id.uuidString) {
                                Text(entry.account.displayName)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                                    .onAppear { draggedAccountID = entry.id }
                            }
                            .dropDestination(for: String.self) { items, _ in
                                defer {
                                    draggedAccountID = nil
                                    dropTargetID = nil
                                }
                                guard let raw = items.first,
                                      let sourceID = UUID(uuidString: raw),
                                      let from = section.entries.firstIndex(where: { $0.id == sourceID }),
                                      let to = section.entries.firstIndex(where: { $0.id == entry.id }),
                                      from != to else {
                                    return false
                                }
                                let destination = to > from ? to + 1 : to
                                actions.moveInSection(section.provider, IndexSet(integer: from), destination)
                                return true
                            } isTargeted: { targeted in
                                if targeted {
                                    dropTargetID = entry.id
                                } else if dropTargetID == entry.id {
                                    dropTargetID = nil
                                }
                            }
                            .overlay(alignment: .top) {
                                if dropTargetID == entry.id,
                                   let dragged = draggedAccountID,
                                   dragged != entry.id,
                                   section.entries.contains(where: { $0.id == dragged }) {
                                    Rectangle()
                                        .fill(Color.accentColor)
                                        .frame(height: 2)
                                        .padding(.horizontal, PopupMetrics.horizontalPadding)
                                }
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
            if height > 0 { contentHeight = height }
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

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
