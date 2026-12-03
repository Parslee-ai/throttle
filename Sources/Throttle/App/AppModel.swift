import AppKit
import Foundation
import Observation
import ServiceManagement

/// `TokenRefresher` is the production credential resolver. The conformance
/// lives here, at the composition root, so `Auth/` stays independent of the
/// scheduler's protocol.
extension TokenRefresher: CredentialResolving {}

/// One login in progress, driven by `AppModel` and drawn by `LoginSheet`.
@MainActor
@Observable
final class LoginFlow: Identifiable {
    enum Phase: Equatable {
        /// Preparing the session (binding the loopback port).
        case starting
        /// The browser is open; waiting for the redirect.
        case waitingForBrowser
        /// Manual mode: waiting for the user to paste the code.
        case awaitingCode
        /// Exchanging the code for tokens.
        case exchanging
        /// Finished with a user-facing, redacted message.
        case failed(String)
    }

    let id = UUID()
    let provider: Provider
    let mode: LoginMode
    /// When set, the login refreshes this account's credential in place.
    let replacing: Account?
    var phase: Phase = .starting
    var pastedCode = ""
    var authorizeURL: URL?

    @ObservationIgnored fileprivate var codeContinuation: CheckedContinuation<String, any Error>?
    @ObservationIgnored fileprivate var task: Task<Void, Never>?

    init(provider: Provider, mode: LoginMode, replacing: Account?) {
        self.provider = provider
        self.mode = mode
        self.replacing = replacing
    }

    /// Hands the pasted code to the waiting flow.
    func submitCode() {
        guard let continuation = codeContinuation else { return }
        codeContinuation = nil
        phase = .exchanging
        continuation.resume(returning: pastedCode)
    }

    /// Abandons the login. Cancelling the task tears the loopback listener down.
    func cancel() {
        if let continuation = codeContinuation {
            codeContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
        task?.cancel()
    }
}

/// The composition root: owns the store, the cache, the scheduler, and the
/// settings, and publishes the two things every view reads: `accounts` in
/// display order and `statuses` by account id.
///
/// Display order is `AccountOrder.grouped`: provider sections, then the
/// selected order within each. The detail window, the bar's number, and the
/// rotation all read this one list.
///
/// Views never touch the store or the scheduler directly. Every mutation goes
/// through a method here, and every error it produces is redacted before it
/// becomes `lastError`.
@MainActor
@Observable
final class AppModel {
    /// Every account in display order (`AccountOrder.grouped`).
    private(set) var accounts: [Account] = []
    private(set) var statuses: [UUID: CachedStatus] = [:]
    /// The newest successful fetch across all accounts, for the footer.
    private(set) var lastUpdated: Date?
    /// A redacted, user-facing description of the last failure. Views show it
    /// once and the user can dismiss it.
    var lastError: String?
    /// The login the detail window's login card is showing, if any. It lives
    /// here, not in the view, so it outlives the panel closing while the
    /// user is in the browser.
    var activeLogin: LoginFlow?
    /// Whether macOS will launch Throttle at login (ISC-127).
    private(set) var launchAtLoginStatus: SMAppService.Status = .notRegistered
    /// Accounts whose banked reset is being spent right now. Their rows show
    /// a spinner; every other row's button still works.
    private(set) var resetsInFlight: Set<UUID> = []
    /// The latest reset message per account. Memory only: it never outlives
    /// the process.
    private(set) var resetNotices: [UUID: ResetNotice] = [:]
    /// What each row may offer while an earlier attempt on its account is
    /// unsettled. No entry means no restriction.
    private(set) var resetGates: [UUID: ResetGate] = [:]

    let settings: AppSettings
    let rotation: RotationController
    /// The Check for Updates flow. It touches the network only when the user
    /// clicks the footer button (ISC-179), and never in a development build.
    let updates: UpdateController
    /// Which copy of Throttle this is. A development build keeps its own
    /// store and never touches the login item or updates.
    let identity: AppIdentity

    @ObservationIgnored private let store: AccountStore
    @ObservationIgnored private let cache: StatusCache
    @ObservationIgnored private let persistence: StatusCachePersistence
    @ObservationIgnored private let scheduler: PollScheduler
    @ObservationIgnored private let registry: ProviderRegistry
    @ObservationIgnored private let diagnostics: Diagnostics
    @ObservationIgnored private let httpClient: URLSessionHTTPClient
    @ObservationIgnored private let loginItems: any LoginItemService
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    /// The store's own order (`sortIndex`), where providers may interleave.
    /// Section moves are translated against it.
    @ObservationIgnored private var storeOrder: [Account] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var resetAttempts = ResetAttempts()
    /// The running reset per account. Owned here, not by any view, so closing
    /// the window or using the row's other actions never cancels one.
    @ObservationIgnored private(set) var resetTasks: [UUID: Task<Void, Never>] = [:]
    /// Per account, the timer that closes a retryable attempt when its retry
    /// window ends, so the gate flips with no click.
    @ObservationIgnored private(set) var retryWindowTasks: [UUID: Task<Void, Never>] = [:]
    /// Waits out the success note's lifetime; the note fades when it returns.
    @ObservationIgnored let successNoteExpiry: @Sendable () async -> Void

    /// Every location comes from `identity`, so a development build opens
    /// its own folder and Keychain service and never the release's.
    /// `directories` and `credentials` are injectable for tests.
    convenience init(
        settings: AppSettings = AppSettings(),
        identity: AppIdentity = .current,
        directories: UserDirectories = .current,
        credentials: (_ service: String) -> any CredentialStore = { KeychainStore(service: $0) },
        loginItems: any LoginItemService = MainAppLoginItem()
    ) {
        let paths = AppPaths.standard(for: identity, in: directories)
        let store = AccountStore(credentials: credentials(identity.keychainService), paths: paths)
        let clock = SystemClock()
        let pollSettings = settings.pollSettings
        let cache = StatusCache(clock: clock, staleAfter: pollSettings.staleAfter)
        let diagnostics = Diagnostics(paths: paths)
        let httpClient = URLSessionHTTPClient()
        let registry = ProviderRegistry(client: httpClient, diagnostics: diagnostics)
        self.init(
            settings: settings,
            store: store,
            cache: cache,
            persistence: StatusCachePersistence(paths: paths, clock: clock),
            scheduler: PollScheduler(
                store: store,
                providers: registry.usageProviders,
                resolver: TokenRefresher(),
                cache: cache,
                settings: pollSettings,
                clock: clock,
                backoffPersistence: BackoffPersistence(paths: paths),
                diagnostics: diagnostics
            ),
            registry: registry,
            diagnostics: diagnostics,
            httpClient: httpClient,
            identity: identity,
            loginItems: loginItems,
            updates: UpdateController(identity: identity, directories: directories)
        )
    }

    /// The composition root with every part supplied. The app uses the
    /// convenience initializer; tests pass their own store, cache, and
    /// scheduler.
    init(
        settings: AppSettings,
        store: AccountStore,
        cache: StatusCache,
        persistence: StatusCachePersistence,
        scheduler: PollScheduler,
        registry: ProviderRegistry,
        diagnostics: Diagnostics,
        httpClient: URLSessionHTTPClient = URLSessionHTTPClient(),
        identity: AppIdentity = .current,
        loginItems: any LoginItemService = MainAppLoginItem(),
        updates: UpdateController? = nil,
        successNoteExpiry: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: ResetMessages.successLifetime)
        }
    ) {
        self.identity = identity
        self.loginItems = loginItems
        self.updates = updates ?? UpdateController(identity: identity)
        self.settings = settings
        self.store = store
        self.cache = cache
        self.persistence = persistence
        self.scheduler = scheduler
        self.registry = registry
        self.diagnostics = diagnostics
        self.httpClient = httpClient
        self.successNoteExpiry = successNoteExpiry
        self.rotation = RotationController(interval: settings.rotationInterval)
    }

    // MARK: Lifecycle

    /// Loads the accounts, starts polling, and starts publishing cache
    /// updates. Safe to call once; later calls are ignored. The returned task
    /// ends once polling has started; it is for tests.
    @discardableResult
    func start() -> Task<Void, Never> {
        guard !started else { return Task {} }
        started = true
        // Version 0.2.0-rc.1 stored the Claude organization's name, which can
        // hold the email, as the plan. It is no plan; drop it once here.
        settings.removePlanLabels { !Formatting.isPlanShaped($0) }
        refreshLaunchAtLoginStatus()
        rotation.start()
        let scheduler = scheduler
        let cache = cache
        let persistence = persistence
        let loading = Task {
            await self.loadAccounts()
            await self.seedCache()
            await persistence.observe(cache)
            await scheduler.observeSleepWake()
            await scheduler.start()
        }
        updatesTask = Task { [weak self] in
            for await snapshot in await cache.updates() {
                guard let self else { return }
                self.apply(snapshot: snapshot)
            }
        }
        return loading
    }

    /// Stops polling and publishing. The app never needs it; a test that
    /// started a model stops it here.
    func stop() async {
        updatesTask?.cancel()
        updatesTask = nil
        rotation.stop()
        await scheduler.stop()
        await persistence.stop()
    }

    private func loadAccounts() async {
        do {
            try await store.load()
            await publishAccounts()
        } catch {
            report(error, context: "Could not read the account list")
        }
    }

    /// Restores the previous run's last known status for every account that
    /// still exists (ISC-90). Entries for removed accounts are dropped.
    private func seedCache() async {
        let known = Set(accounts.map(\.id))
        let persisted = await persistence.load().filter { known.contains($0.key) }
        guard !persisted.isEmpty else { return }
        await cache.seed(from: persisted)
    }

    private func publishAccounts() async {
        let list = await store.accounts()
        storeOrder = list
        rebuildAccountOrder()
    }

    private func rebuildAccountOrder() {
        let ordered = AccountOrder.grouped(storeOrder, mode: settings.accountOrder, statuses: statuses)
        accounts = ordered
        rotation.setAccounts(ordered)
    }

    private func apply(snapshot: [UUID: CachedStatus]) {
        statuses = snapshot
        rotation.statuses = snapshot
        rebuildAccountOrder()
        lastUpdated = snapshot.values
            .filter { $0.lastGoodWindows != nil }
            .map(\.status.fetchedAt)
            .max()
        adoptProviderEmails(from: snapshot)
        adoptPlanLabels(from: snapshot)
        liftReadingGates()
    }

    /// A new snapshot may carry the reading an `.awaitingReading` gate waits
    /// for. The scheduler, which numbers reads, decides whether it does.
    private func liftReadingGates() {
        let waiting = resetGates.filter { $0.value == .awaitingReading }.map(\.key)
        guard !waiting.isEmpty else { return }
        let scheduler = scheduler
        Task {
            for accountID in waiting {
                let state = await scheduler.resetAttemptState(for: accountID)
                guard resetGates[accountID] == .awaitingReading, !resetsInFlight.contains(accountID) else { continue }
                adoptAttemptState(state, for: accountID, label: nil)
                settleResetMessage(accountID)
            }
        }
    }

    /// The plan badge follows what the usage payload reports (ISC-74), so a
    /// plan change shows up without a re-login.
    private func adoptPlanLabels(from snapshot: [UUID: CachedStatus]) {
        for account in accounts {
            guard let plan = snapshot[account.id]?.status.planLabel, Formatting.isPlanShaped(plan),
                  plan != settings.planLabel(for: account.id) else { continue }
            settings.setPlanLabel(plan, for: account.id)
        }
    }

    /// An imported account starts life labelled by its source tool; once a
    /// fetch returns the real email the row adopts it.
    private func adoptProviderEmails(from snapshot: [UUID: CachedStatus]) {
        for account in accounts {
            guard let entry = snapshot[account.id], entry.status.state == .ok else { continue }
            let email = entry.status.email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !email.isEmpty, email != account.email, email.contains("@") else { continue }
            Task {
                try? await store.updateEmail(id: account.id, email: email)
                await publishAccounts()
            }
        }
    }

    // MARK: Settings

    var canReorderAccounts: Bool { settings.accountOrder == .manual }

    /// Reorders cached display data only; polling and rotation cadence stay put.
    func setAccountOrder(_ mode: AccountOrder.Mode) {
        settings.accountOrder = mode
        rebuildAccountOrder()
    }

    /// Pushes the current settings into the scheduler and the rotation.
    func applySettings() {
        rotation.interval = settings.rotationInterval
        let pollSettings = settings.pollSettings
        Task { await scheduler.update(settings: pollSettings) }
    }

    /// Why the launch-at-login toggle is disabled, or `nil` when it works.
    /// A development build never registers: a stale copy in a build folder
    /// would otherwise start at login and poll as if it were the app.
    var launchAtLoginRestriction: String? {
        identity.isDevelopmentBuild ? AppIdentity.developmentBuildRestriction : nil
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard launchAtLoginRestriction == nil else { return }
        do {
            if enabled {
                try loginItems.register()
            } else {
                try loginItems.unregister()
            }
            settings.launchAtLogin = enabled
        } catch {
            report(error, context: enabled ? "Could not enable launch at login" : "Could not disable launch at login")
        }
        refreshLaunchAtLoginStatus()
    }

    func refreshLaunchAtLoginStatus() {
        guard launchAtLoginRestriction == nil else { return }
        launchAtLoginStatus = loginItems.status
    }

    // MARK: Accounts

    func refreshAll() {
        Task { await scheduler.refreshNow() }
    }

    /// The scheduler refreshes in whole cycles; a per-row refresh runs one now,
    /// which still honours single-flight and any active backoff (ISC-101).
    func refresh(_ account: Account) {
        refreshAll()
    }

    /// The user's override for a provider throttle: clears the rate-limit
    /// horizon for the account's provider and fetches now.
    func retryProvider(for account: Account) {
        Task { await scheduler.retryProvider(account.provider) }
    }

    /// Shows `diagnostics.log` in Finder, creating an empty file first if no
    /// event has been written yet.
    func revealDiagnosticsLog() {
        let diagnostics = diagnostics
        Task {
            await diagnostics.ensureFileExists()
            NSWorkspace.shared.activateFileViewerSelecting([diagnostics.fileURL])
        }
    }

    // MARK: Banked reset

    /// What the reset confirmation calls when the owner confirms. The choice
    /// is checked against the account as it is now, not as it was when the
    /// card opened (`ResetConfirmation.outcome`): a kind that dropped to 0,
    /// vanished or became blocked sends nothing and the row says why, and a
    /// retry whose attempt has since ended sends nothing at all.
    func confirmReset(_ account: Account, choice: ResetConfirmation.Choice) {
        let outcome = ResetConfirmation.outcome(
            of: choice,
            status: statuses[account.id]?.status,
            gate: resetGates[account.id]
        )
        switch outcome {
        case .send(let kind, let retrying):
            useReset(account, choice: kind, retrying: retrying)
        case .hold(_, let label):
            guard let notice = ResetConfirmation.heldNotice(
                for: outcome,
                providerName: account.provider.displayName,
                now: Date(),
                otherKindSpendable: ResetMessages.otherKindSpendable(statuses[account.id]?.status.resetKinds,
                                                                     besides: choice.kind)
            ) else { return }
            settleResetMessage(account.id, to: notice, kindLabel: label)
        }
    }

    /// Spends one banked reset for the account. Called only after the user
    /// confirmed. The count is checked again here, because a poll may have
    /// landed while the confirmation was open; at 0 nothing is sent.
    ///
    /// `choice` is the kind the user picked, `nil` on a row with no kinds.
    /// It goes to the adapter untouched. While an earlier attempt for another
    /// kind is unfinished, nothing is sent and that attempt is left as it is.
    ///
    /// `retrying` is true when the user confirmed a retry of an unsettled
    /// attempt, and false for a new one. A retry reuses that attempt's id and
    /// skips the count check, because the reading may show the kind spent by
    /// the very send being retried. A retry whose attempt has ended sends
    /// nothing and never becomes a new attempt.
    ///
    /// For a provider with a retry window, `resetGates` follows the
    /// scheduler: while a gate is up, a new attempt sends nothing.
    func useReset(_ account: Account, choice: ResetKind.Key? = nil, retrying: Bool = false) {
        guard !resetsInFlight.contains(account.id) else { return }
        let accountID = account.id
        let windowed = scheduler.hasResetRetryWindow(account.provider)
        // Taken now: the read after the attempt may drop the kind. A retry
        // whose kind is already gone keeps the label its gate was given.
        let kindLabel = choice.flatMap { key in
            statuses[accountID]?.status.resetKinds?.first { $0.key == key }?.label
                ?? retryLabel(for: accountID, choice: key)
        }
        let attemptID: UUID
        if retrying {
            guard let pending = resetAttempts.pendingID(for: accountID, choice: choice) else { return }
            if windowed {
                guard case .retryOnly(let kind, _) = resetGates[accountID], kind == choice else { return }
            }
            attemptID = pending
        } else {
            if windowed, resetGates[accountID] != nil { return }
            guard let count = statuses[accountID]?.status.resetCreditsAvailable, count > 0 else {
                settleResetMessage(accountID, to: ResetNotice(ResetMessages.noResets, kind: .failure), kindLabel: kindLabel)
                return
            }
            guard let id = resetAttempts.attemptID(for: accountID, choice: choice) else { return }
            attemptID = id
        }
        resetNotices[accountID] = nil
        resetsInFlight.insert(accountID)
        let scheduler = scheduler
        // Owned by the model, not the window: closing the window does not
        // cancel the reset. The result is keyed by id, so a rename or move
        // while it runs lands it on the same row.
        let providerName = account.provider.displayName
        resetTasks[accountID] = Task {
            let result = await scheduler.useReset(accountID: accountID, attemptID: attemptID, choice: choice)
            // Read before the row takes clicks again, so no click lands
            // between the result and the gate it sets.
            let state = windowed ? await scheduler.resetAttemptState(for: accountID) : nil
            resetsInFlight.remove(accountID)
            resetTasks[accountID] = nil
            resetAttempts.finish(accountID, with: result)
            // A row removed during the reset gets no message back.
            guard accounts.contains(where: { $0.id == accountID }) else { return }
            if windowed {
                adoptAttemptState(state, for: accountID, label: kindLabel)
            }
            let otherSpendable = ResetMessages.otherKindSpendable(statuses[accountID]?.status.resetKinds, besides: choice)
            let notice = ResetMessages.notice(for: result, providerName: providerName, now: Date(),
                                              kindLabel: kindLabel, otherKindSpendable: otherSpendable)
            settleResetMessage(accountID, to: notice, kindLabel: kindLabel, endingAttempt: true)
        }
    }

    private func retryLabel(for accountID: UUID, choice: ResetKind.Key) -> String? {
        guard case .retryOnly(choice, let label) = resetGates[accountID] else { return nil }
        return label
    }

    /// Sets the row's gate from the scheduler's word on its attempt. `label`
    /// is the kind's label at the click; a gate already showing the same
    /// kind keeps its own when the kind has since gone from the reading.
    ///
    /// With `closedWithNoClick`, the attempt has just been closed by its
    /// window ending, and a row now waiting for a reading says so.
    /// The row's message is the caller's to settle once the state is in.
    private func adoptAttemptState(_ state: ResetAttemptState?, for accountID: UUID, label: String?) {
        resetAttempts.adopt(accountID, state: state)
        switch state {
        case .retryable(let attemptID, let choice, _):
            var shown = label
            if shown == nil, case .retryOnly(let kind, let earlier) = resetGates[accountID], kind == choice {
                shown = earlier
            }
            resetGates[accountID] = .retryOnly(kind: choice, label: shown)
            watchRetryWindow(accountID, attemptID: attemptID)
        case .awaitingReading:
            resetGates[accountID] = .awaitingReading
            stopWatchingRetryWindow(accountID)
        case nil:
            resetGates[accountID] = nil
            stopWatchingRetryWindow(accountID)
        }
    }

    /// Closes the attempt when its window ends, so the row flips to
    /// `.awaitingReading` with no click, then asks for the one read.
    private func watchRetryWindow(_ accountID: UUID, attemptID: UUID) {
        retryWindowTasks[accountID]?.cancel()
        let scheduler = scheduler
        retryWindowTasks[accountID] = Task {
            let closed = await scheduler.closeAttemptWhenWindowEnds(accountID, attemptID: attemptID)
            guard !Task.isCancelled, closed == .awaitingReading,
                  !resetsInFlight.contains(accountID) else { return }
            retryWindowTasks[accountID] = nil
            adoptAttemptState(closed, for: accountID, label: nil)
            settleResetMessage(accountID, endingAttempt: true)
            let after = await scheduler.readAfterClosedAttempt(accountID)
            guard !Task.isCancelled, resetGates[accountID] == .awaitingReading,
                  !resetsInFlight.contains(accountID) else { return }
            adoptAttemptState(after, for: accountID, label: nil)
            settleResetMessage(accountID)
        }
    }

    private func stopWatchingRetryWindow(_ accountID: UUID) {
        retryWindowTasks.removeValue(forKey: accountID)?.cancel()
    }

    /// Decides what the row says about its reset, and is the only place that
    /// does: every caller has already adopted the attempt's final state.
    /// `notice` is the message for what just happened (a result, a held
    /// click); without one, the row's current message is checked again.
    ///
    /// A message promising a free retry stays only while the row holds a
    /// retryable attempt. Otherwise the next click is a new attempt that can
    /// spend a reset, so the promise goes: it reads "Unexpected answer" when
    /// the attempt has just ended with no definite answer (`endingAttempt`)
    /// or the row waits for a fresh reading, and is dropped otherwise.
    private func settleResetMessage(_ accountID: UUID, to notice: ResetNotice?? = .none,
                                    kindLabel: String? = nil, endingAttempt: Bool = false) {
        let waiting = resetGates[accountID] == .awaitingReading
        var shown = notice ?? resetNotices[accountID]
        if endingAttempt, notice == nil, waiting {
            shown = unexpectedAnswer(accountID)
        }
        if shown?.promisesRetry == true, !resetAttempts.isRetryable(accountID) {
            shown = endingAttempt || waiting ? unexpectedAnswer(accountID) : nil
        }
        if let shown {
            showResetNotice(shown, for: accountID, kindLabel: kindLabel)
        } else {
            resetNotices[accountID] = nil
        }
    }

    private func unexpectedAnswer(_ accountID: UUID) -> ResetNotice? {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return nil }
        return ResetMessages.notice(for: .outcome(.unexpected), providerName: account.provider.displayName, now: Date())
    }

    /// Drops everything the model holds about the account's attempt.
    private func forgetResetAttempt(_ accountID: UUID) {
        resetAttempts.forget(accountID)
        resetGates[accountID] = nil
        stopWatchingRetryWindow(accountID)
        settleResetMessage(accountID)
    }

    /// A login for the account finished, new or repeated. Whatever the
    /// adapter and the scheduler remember from the earlier sign-in, the
    /// attempt and its kind included, is dropped before the first read.
    func accountDidSignIn(_ accountID: UUID, provider: Provider) async {
        await registry.usageProvider(for: provider).accountDidSignIn(accountID)
        await scheduler.accountDidSignIn(accountID)
        forgetResetAttempt(accountID)
    }

    /// Closes the row's reset message.
    func dismissResetNotice(for account: Account) {
        resetNotices[account.id] = nil
    }

    /// Every reset message reaches the row and VoiceOver here, and only
    /// here, so each is announced once and with the kind it was for. Only
    /// `settleResetMessage` calls it.
    private func showResetNotice(_ notice: ResetNotice, for accountID: UUID, kindLabel: String? = nil) {
        guard resetNotices[accountID]?.id != notice.id else { return }
        resetNotices[accountID] = notice
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: ResetMessages.announcement(for: notice, kindLabel: kindLabel),
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
        guard notice.kind == .success else { return }
        let expiry = successNoteExpiry
        Task { [weak self] in
            await expiry()
            guard let self, self.resetNotices[accountID]?.id == notice.id else { return }
            self.resetNotices[accountID] = nil
        }
    }

    func remove(_ account: Account) {
        resetNotices[account.id] = nil
        forgetResetAttempt(account.id)
        let scheduler = scheduler
        Task {
            await scheduler.forgetResetAttempt(account.id)
            do {
                try await store.remove(id: account.id)
                // A read still running for the account can no longer write it.
                await cache.forget(account.id)
                settings.removeMeta(for: account.id)
                await publishAccounts()
                await cache.retain(accountIDs: Set(accounts.map(\.id)))
            } catch {
                report(error, context: "Could not remove the account")
            }
        }
    }

    /// Moves the account one place earlier within its provider section.
    func moveUp(_ account: Account) {
        guard let position = sectionPosition(of: account) else { return }
        move(account, toSectionPosition: position - 1)
    }

    /// Moves the account one place later within its provider section.
    func moveDown(_ account: Account) {
        guard let position = sectionPosition(of: account) else { return }
        move(account, toSectionPosition: position + 1)
    }

    /// Moves an account to a position within its provider section and
    /// persists the new order (ISC-92). The account never leaves its section.
    func move(_ account: Account, toSectionPosition position: Int) {
        guard canReorderAccounts,
              let index = AccountOrder.storeIndex(moving: account.id, toSectionPosition: position, storeOrder: storeOrder) else {
            return
        }
        Task {
            do {
                try await store.move(id: account.id, to: index)
                await publishAccounts()
            } catch {
                report(error, context: "Could not reorder the accounts")
            }
        }
    }

    /// A list drag inside one provider section: `source` and `destination`
    /// in SwiftUI's `onMove` terms for that section's rows, where the
    /// destination is an insertion point in the pre-move list.
    func move(in provider: Provider, from source: IndexSet, to destination: Int) {
        let section = accounts.filter { $0.provider == provider }
        guard let from = source.first, section.indices.contains(from) else { return }
        let target = from < destination ? destination - 1 : destination
        guard target != from else { return }
        move(section[from], toSectionPosition: target)
    }

    private func sectionPosition(of account: Account) -> Int? {
        accounts.filter { $0.provider == account.provider }.firstIndex { $0.id == account.id }
    }

    /// Names the account, or clears its name when `name` is blank, and
    /// persists it. The email stays as it was.
    func rename(_ account: Account, to name: String) {
        Task {
            do {
                try await store.setNickname(id: account.id, to: name)
                await publishAccounts()
            } catch {
                report(error, context: "Could not rename the account")
            }
        }
    }

    func planLabel(for account: Account) -> String? {
        settings.planLabel(for: account.id)
    }

    // MARK: Login

    /// Starts a new-account login and shows the login card.
    func addAccount(provider: Provider, mode: LoginMode) {
        startLogin(provider: provider, mode: mode, replacing: nil)
    }

    /// Re-runs the provider's login for an existing account (ISC-121). The
    /// account keeps its id and position whatever email the provider reports.
    func reLogin(_ account: Account, mode: LoginMode = .loopback) {
        startLogin(provider: account.provider, mode: mode, replacing: account)
    }

    private func startLogin(provider: Provider, mode: LoginMode, replacing: Account?) {
        activeLogin?.cancel()
        let flow = LoginFlow(provider: provider, mode: mode, replacing: replacing)
        activeLogin = flow
        flow.task = Task { [weak self] in
            await self?.run(flow)
        }
    }

    private func run(_ flow: LoginFlow) async {
        do {
            let session = try await login(for: flow.provider).begin(mode: flow.mode)
            try Task.checkCancellation()
            flow.authorizeURL = session.authorizeURL
            NSWorkspace.shared.open(session.authorizeURL)

            let result: LoginResult
            if session.expectsManualCode {
                flow.phase = .awaitingCode
                let code = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                    flow.codeContinuation = continuation
                }
                flow.phase = .exchanging
                result = try await session.completion(code)
            } else {
                flow.phase = .waitingForBrowser
                result = try await session.completion(nil)
            }
            try Task.checkCancellation()
            try await store(result, for: flow)
            if activeLogin === flow { activeLogin = nil }
        } catch is CancellationError {
            if activeLogin === flow { activeLogin = nil }
        } catch {
            flow.phase = .failed(Self.message(for: error))
        }
    }

    private func login(for provider: Provider) -> any OAuthLogin {
        registry.login(for: provider, client: httpClient)
    }

    /// Persists a finished login. A new login dedupes by provider + email
    /// (ISC-93). A re-login keeps the same account even when the provider now
    /// reports a different email.
    private func store(_ result: LoginResult, for flow: LoginFlow) async throws {
        let account: Account
        if let existing = flow.replacing,
           existing.email.caseInsensitiveCompare(result.email) != .orderedSame {
            try await store.updateCredential(result.credential, for: existing.id)
            try await store.updateEmail(id: existing.id, email: result.email)
            account = existing
        } else {
            account = try await store.add(provider: flow.provider, email: result.email, credential: result.credential)
        }
        if let plan = result.planLabel, !plan.isEmpty {
            settings.setPlanLabel(plan, for: account.id)
        }
        // The adapter may remember the account from its old sign-in (such as
        // the plan); the new sign-in replaces all of it.
        await accountDidSignIn(account.id, provider: flow.provider)
        await publishAccounts()
        await scheduler.refreshNow()
    }

    // MARK: Import

    /// Reads the other tool's login now. Called only from the import action,
    /// never at launch (ISC-137).
    func importCandidates(for provider: Provider) -> [ImportCandidate] {
        registry.importCandidates(for: provider)
    }

    /// Whether the provider's import source could exist on this Mac. At most a
    /// file-existence check; nothing is read until the user imports.
    func importSourceExists(for provider: Provider) -> Bool {
        registry.importSourceExists(for: provider)
    }

    func importAccount(_ candidate: ImportCandidate) {
        Task {
            do {
                let account = try await store.add(
                    provider: candidate.provider,
                    email: candidate.label,
                    credential: candidate.credential
                )
                await accountDidSignIn(account.id, provider: candidate.provider)
                await publishAccounts()
                await scheduler.refreshNow()
            } catch {
                report(error, context: "Could not import the account")
            }
        }
    }

    // MARK: Errors

    private func report(_ error: any Error, context: String) {
        lastError = Redactor.redact("\(context): \(Self.message(for: error))")
    }

    /// A short, redacted, user-facing message for any error.
    static func message(for error: any Error) -> String {
        let raw: String
        switch error {
        case let login as LoginError:
            raw = login.errorDescription ?? "The sign-in failed."
        case let described as any CustomStringConvertible:
            raw = described.description
        case let localized as any LocalizedError:
            raw = localized.errorDescription ?? localized.localizedDescription
        default:
            raw = error.localizedDescription
        }
        return Redactor.redact(raw)
    }
}
