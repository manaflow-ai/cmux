@testable import CmuxNextHibernation
import CmuxNextWakeups
import Testing

/// Motion quiet-window throttling for ``WorkspacePrewarmer``.
/// Every test touching ``MainFrameBudget/live`` is strictly synchronous on `@MainActor` with `defer` restoration so
/// it cannot interleave with concurrent async tests in `CmuxNextAppTests`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct WorkspacePrewarmerMotionHoldTests {
    private final class FakeView {
        let id: String
        init(_ id: String) { self.id = id }
    }

    private static let roomy = WorkspacePrewarmBudget(mounts: 2, contents: 2, neighborRadius: 1, attaches: 4)

    private static func makeHarness(
        order: [String] = ["w1", "w2", "w3", "w4"],
        shown: @escaping @MainActor () -> String?,
        parked: @escaping @MainActor (String) -> FakeView? = { _ in nil },
        built: @escaping @MainActor (String) -> Void,
        warmed: @escaping @MainActor (String) -> Void,
        warmStepsCalled: @escaping @MainActor (String) -> Void = { _ in },
        attached: @escaping @MainActor (String) -> Void = { _ in }
    ) -> WorkspacePrewarmer<FakeView>.Hooks {
        .init(
            shown: shown,
            parked: parked,
            order: { order },
            budget: { roomy },
            build: { id in
                built(id)
                return FakeView(id)
            },
            teardown: { _ in },
            isWaiting: { _ in true },
            warmSteps: { view, limit in
                warmStepsCalled(view.id)
                return (0..<min(limit, 1)).map { _ in { warmed(view.id) } }
            },
            workspaceTabs: { id in ["tab-\(id)"] },
            screenTabs: { _ in [] },
            dropAttach: { _ in false },
            attachTab: { key in
                attached(key)
                return true
            }
        )
    }

    @Test func customEnqueueWithoutLiveBudgetRunsUnchanged() {
        let previous = MainFrameBudget.live
        MainFrameBudget.live = nil
        defer { MainFrameBudget.live = previous }

        var built: [String] = []
        var warmed: [String] = []
        var queue: [@MainActor () -> Void] = []
        let hooks = Self.makeHarness(shown: { "w1" }, built: { built.append($0) }, warmed: { warmed.append($0) })
        let prewarmer = WorkspacePrewarmer<FakeView>(owner: "test", enqueue: { queue.append($0) }, hooks: hooks)
        defer { prewarmer.dropAll() }

        prewarmer.intent("w2", cause: "row")
        while !queue.isEmpty { queue.removeFirst()() }
        #expect(built == ["w2"])
        #expect(warmed == ["w2"])
    }

    @Test func mountWarmAndStepAheadDeferWhileLiveMotionHoldIsActive() {
        let previous = MainFrameBudget.live
        let clock = PrewarmClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        MainFrameBudget.live = budget
        defer { MainFrameBudget.live = previous }

        var built: [String] = []
        var warmed: [String] = []
        var attached: [String] = []
        var queue: [@MainActor () -> Void] = []
        let hooks = Self.makeHarness(
            shown: { "w2" },
            built: { built.append($0) },
            warmed: { warmed.append($0) },
            attached: { attached.append($0) }
        )
        let prewarmer = WorkspacePrewarmer<FakeView>(owner: "test", enqueue: { queue.append($0) }, hooks: hooks)
        defer { prewarmer.dropAll() }
        prewarmer.didShow("w1")
        prewarmer.didShow("w2")

        let hold = budget.beginMotionHold(reason: "split")
        // stepAhead via shownRested defers completely during motion hold.
        prewarmer.shownRested("w2")
        #expect(queue.isEmpty && built.isEmpty && warmed.isEmpty && attached.isEmpty)
        #expect(prewarmer.counts["stepAhead"] == nil)

        // Direct mount intent defers its view build during motion hold.
        prewarmer.intent("w4", cause: "row")
        #expect(queue.isEmpty && built.isEmpty && warmed.isEmpty)

        // Releasing the hold enqueues deferred work; draining builds and warms w3 (stepAhead) and w4 (row).
        clock.advance(ms: 100)
        budget.endMotionHold(hold)
        while !queue.isEmpty { queue.removeFirst()() }
        #expect(built == ["w3", "w4"])
        #expect(warmed == ["w3", "w4"])
        #expect(prewarmer.counts["stepAhead"] == 1)
    }

    @Test func parkedViewWarmDefersStepGenerationUntilMotionHoldEnds() {
        let previous = MainFrameBudget.live
        let clock = PrewarmClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        MainFrameBudget.live = budget
        defer { MainFrameBudget.live = previous }

        let parkedView = FakeView("w2")
        var warmStepsCalls: [String] = []
        var warmed: [String] = []
        var queue: [@MainActor () -> Void] = []
        let hooks = Self.makeHarness(
            shown: { "w1" },
            parked: { $0 == "w2" ? parkedView : nil },
            built: { _ in },
            warmed: { warmed.append($0) },
            warmStepsCalled: { warmStepsCalls.append($0) }
        )
        let prewarmer = WorkspacePrewarmer<FakeView>(owner: "test", enqueue: { queue.append($0) }, hooks: hooks)
        defer { prewarmer.dropAll() }

        let hold = budget.beginMotionHold(reason: "zoom")
        prewarmer.intent("w2", cause: "row")
        #expect(warmStepsCalls.isEmpty && warmed.isEmpty && queue.isEmpty)

        budget.endMotionHold(hold)
        while !queue.isEmpty { queue.removeFirst()() }
        #expect(warmStepsCalls == ["w2"])
        #expect(warmed == ["w2"])
    }

    @Test func alreadyEnqueuedStepYieldsWhenMotionHoldStartsBeforeExecution() {
        let previous = MainFrameBudget.live
        let clock = PrewarmClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        MainFrameBudget.live = budget
        defer { MainFrameBudget.live = previous }

        var built: [String] = []
        var queue: [@MainActor () -> Void] = []
        let hooks = Self.makeHarness(shown: { "w1" }, built: { built.append($0) }, warmed: { _ in })
        let prewarmer = WorkspacePrewarmer<FakeView>(owner: "test", enqueue: { queue.append($0) }, hooks: hooks)
        defer { prewarmer.dropAll() }

        prewarmer.intent("w2", cause: "row")
        #expect(queue.count == 1)

        // Motion starts after enqueue, before the frame drains it.
        let hold = budget.beginMotionHold(reason: "zoom")
        let pending = queue.removeFirst()
        pending()
        #expect(built.isEmpty, "step dequeued during a motion hold must re-defer instead of building")

        budget.endMotionHold(hold)
        #expect(queue.count == 1)
        while !queue.isEmpty { queue.removeFirst()() }
        #expect(built == ["w2"])
    }

    @Test func dropAllCancelsMotionDeferredSteps() {
        let previous = MainFrameBudget.live
        let clock = PrewarmClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        MainFrameBudget.live = budget
        defer { MainFrameBudget.live = previous }

        var built: [String] = []
        var queue: [@MainActor () -> Void] = []
        let hooks = Self.makeHarness(shown: { "w1" }, built: { built.append($0) }, warmed: { _ in })
        let prewarmer = WorkspacePrewarmer<FakeView>(owner: "test", enqueue: { queue.append($0) }, hooks: hooks)

        let hold = budget.beginMotionHold(reason: "close")
        prewarmer.intent("w2", cause: "row")
        prewarmer.dropAll()
        budget.endMotionHold(hold)
        while !queue.isEmpty { queue.removeFirst()() }
        #expect(built.isEmpty)
    }

    @Test func schedulerBackedPrewarmerYieldsToItsOwnBudgetsMotionHold() {
        let clock = PrewarmClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let work = MainWorkScheduler.testing(budget: budget) { _ in PrewarmFakeLink() }
        var built: [String] = []
        let hooks = Self.makeHarness(shown: { "w1" }, built: { built.append($0) }, warmed: { _ in })
        let prewarmer = WorkspacePrewarmer<FakeView>(owner: "test", on: work, hooks: hooks)
        defer { prewarmer.dropAll() }

        let step = 1.0 / 60
        let hold = budget.beginMotionHold(reason: "pane-split")
        prewarmer.intent("w2", cause: "row")
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1.0, refreshInterval: step)
        #expect(built.isEmpty)

        budget.endMotionHold(hold)
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1.0 + step, refreshInterval: step)
        #expect(built == ["w2"])
    }
}

@MainActor
private final class PrewarmClock {
    private var now: UInt64 = 1_000_000_000
    var read: () -> UInt64 { { [self] in self.now } }
    func advance(ms: Double) { now += UInt64((ms * 1_000_000).rounded()) }
}

@MainActor
private final class PrewarmFakeLink: FrameLink {
    var isPaused = false
    func invalidate() {}
}
