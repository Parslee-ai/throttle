import Observation
import os
import XCTest
@testable import Throttle

@MainActor
final class AccountOrderingModelTests: XCTestCase {
    func testAscendingModeAndCacheChangesPreserveParityWithoutSideEffects() async throws {
        try await assertModeAndCacheChanges(.earliestReset)
    }

    func testDescendingModeAndCacheChangesPreserveParityWithoutSideEffects() async throws {
        try await assertModeAndCacheChanges(.latestReset)
    }

    private func assertModeAndCacheChanges(_ mode: AccountOrder.Mode) async throws {
        let f = PollingFixture(settings: PollSettings(stagger: 0))
        let h = ModelHarness(fixture: f)
        h.model.settings.accountOrder = .manual // Exercise the retained internal manual seam explicitly.
        let a = try await f.addAccount(.openai, email: "a@example.com")
        let b = try await f.addAccount(.openai, email: "b@example.com")
        let other = try await f.addAccount(.anthropic, email: "other@example.com")
        await h.start()
        h.model.rotation.stop()
        let saved = await f.store.accounts()
        let manualIDs = [other.id, a.id, b.id]
        XCTAssertEqual(h.model.accounts.map(\.id), manualIDs)
        await record(a, reset: 900, fixture: f)
        await record(b, reset: 100, fixture: f)
        await h.waitForStatus("both reset dates published") {
            $0[b.id]?.status.windows.first?.resetsAt == UIFixtures.now.addingTimeInterval(100)
        }
        h.model.rotation.tick() // Keep a selected while it changes position.
        XCTAssertEqual(h.model.rotation.current?.id, a.id)
        let reads = f.totalFetches
        let sleeps = f.clock.recordedSleeps.count
        let rotationIntervalChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = h.model.rotation.interval
        } onChange: {
            rotationIntervalChanged.withLock { $0 = true }
        }
        h.model.setAccountOrder(mode)
        XCTAssertFalse(h.model.canReorderAccounts)
        let beforeUpdate = mode == .earliestReset ? [other.id, b.id, a.id] : manualIDs
        XCTAssertEqual(h.model.accounts.map(\.id), beforeUpdate)
        assertParity(h.model)
        XCTAssertEqual(h.model.rotation.current?.id, a.id)
        XCTAssertEqual(h.model.rotation.currentNumber, mode == .earliestReset ? 3 : 2)

        h.model.moveUp(a)
        h.model.moveDown(b)
        h.model.move(a, toSectionPosition: 0)
        h.model.move(in: .openai, from: IndexSet(integer: 0), to: 2)
        // Awaiting the store also gives any accidentally queued move task a turn.
        for _ in 0..<10 { await Task.yield() }
        let afterMoves = await f.store.accounts()
        XCTAssertEqual(afterMoves, saved, "automatic mode never writes sortIndex")

        await record(a, reset: -200, fixture: f)
        let afterUpdate = mode == .earliestReset ? manualIDs : [other.id, b.id, a.id]
        await h.waitForModel("cache update reordered accounts") {
            $0.accounts.map(\.id) == afterUpdate
        }
        assertParity(h.model)
        XCTAssertEqual(h.model.rotation.current?.id, a.id)
        XCTAssertEqual(h.model.rotation.currentNumber, mode == .earliestReset ? 2 : 3)
        h.model.setAccountOrder(mode == .earliestReset ? .latestReset : .earliestReset)
        XCTAssertFalse(h.model.canReorderAccounts)
        XCTAssertEqual(h.model.accounts.map(\.id), beforeUpdate)
        assertParity(h.model)
        XCTAssertEqual(h.model.rotation.current?.id, a.id)
        h.model.setAccountOrder(.manual)
        XCTAssertTrue(h.model.canReorderAccounts)
        XCTAssertEqual(h.model.accounts.map(\.id), manualIDs)
        assertParity(h.model)
        XCTAssertFalse(rotationIntervalChanged.withLock { $0 }, "ordering never writes rotation cadence")
        XCTAssertEqual(f.totalFetches, reads)
        XCTAssertEqual(f.clock.recordedSleeps.count, sleeps, "ordering never updates the scheduler")
        XCTAssertEqual(f.openai.refreshCount + f.anthropic.refreshCount, 0)
        XCTAssertEqual(f.openai.resetCount + f.anthropic.resetCount, 0)
        await h.model.stop()
        await h.cleanUp()
    }

    func testDefaultAscendingChoiceAppliesWithoutOpeningControls() async throws {
        try await assertAutomaticChoiceBeforeLaunch(.earliestReset)
    }

    func testDescendingChoiceAppliesWhenSelectedBeforeLaunch() async throws {
        try await assertAutomaticChoiceBeforeLaunch(.latestReset)
    }

    private func assertAutomaticChoiceBeforeLaunch(_ mode: AccountOrder.Mode) async throws {
        let f = PollingFixture(settings: PollSettings(stagger: 0))
        let h = ModelHarness(fixture: f)
        XCTAssertEqual(h.model.settings.accountOrder, .earliestReset)
        if mode == .latestReset { h.model.settings.accountOrder = mode }
        let a = try await f.addAccount(.openai, email: "a@example.com")
        let b = try await f.addAccount(.openai, email: "b@example.com")
        await record(a, reset: 900, fixture: f)
        await record(b, reset: 100, fixture: f)
        await h.start()
        await h.stopPolling()
        h.model.rotation.stop()
        // The first poll replaced seeded values. Re-publish through the cache.
        await record(a, reset: 900, fixture: f)
        await record(b, reset: 100, fixture: f)
        let expected = mode == .earliestReset ? [b.id, a.id] : [a.id, b.id]
        await h.waitForModel("automatic choice applied without opening controls") {
            $0.accounts.map(\.id) == expected
                && $0.statuses[b.id]?.status.windows.first?.resetsAt == UIFixtures.now.addingTimeInterval(100)
        }
        assertParity(h.model)
        await h.model.stop()
        await h.cleanUp()
    }

    private func record(_ account: Account, reset: TimeInterval, fixture: PollingFixture) async {
        let status = UIFixtures.cached(for: account, windows: [
            UIFixtures.window("7d", label: "Weekly", used: 10, resetsIn: reset)
        ]).status
        await fixture.cache.recordSuccess(status, at: fixture.clock.now())
    }

    private func assertParity(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line) {
        let entries = AccountOrder.sections(model.accounts, mode: model.settings.accountOrder,
                                            statuses: model.statuses).flatMap(\.entries)
        XCTAssertEqual(entries.map(\.id), model.rotation.accounts.map(\.id), file: file, line: line)
        XCTAssertEqual(entries.map(\.number), Array(1...entries.count), file: file, line: line)
    }
}
