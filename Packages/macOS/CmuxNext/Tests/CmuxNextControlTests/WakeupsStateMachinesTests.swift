import CmuxNextCompat
@testable import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Observation
import Testing

/// Deterministic tests for the explicit `Phase` state machines of ``QuietHold``, ``ObservationDeadline``,
/// and ``IdleSpare``.
@MainActor @Suite(.timeLimit(.minutes(1))) struct WakeupsStateMachinesTests {
    // MARK: QuietHold

    @Test func quietHoldTransitionsAndIgnoresDuplicateActiveUpdates() async throws {
        let clock = ManualClock()
        let hold = QuietHold(owner: "test.quiet", delay: .seconds(1), clock: clock)
        let log = EventLog()

        #expect(hold.phase == .inactive)
        #expect(hold.phaseLabel == "inactive")
        #expect(!hold.held)

        hold.update(true) { log.events.append("first") }
        #expect(hold.phase == .holding(generation: 1))
        #expect(hold.phaseLabel == "holding")
        #expect(hold.held)

        // Repeated active updates during `.holding` do not bump generation or replace the wait.
        hold.update(true) { log.events.append("duplicate") }
        #expect(hold.phase == .holding(generation: 1))

        try await clock.waitForSleeper()
        clock.advance(by: .seconds(1))
        for _ in 0..<200 where hold.phase != .shown { await Task.yield() }
        #expect(hold.phase == .shown)
        #expect(hold.phaseLabel == "shown")
        #expect(!hold.held)
        #expect(log.events == ["first"])

        // Repeated active update while `.shown` stays `.shown` and never re-fires `onShow`.
        hold.update(true) { log.events.append("after-shown") }
        #expect(hold.phase == .shown)
        #expect(log.events == ["first"])

        hold.update(false) { log.events.append("inactive") }
        #expect(hold.phase == .inactive)
        #expect(hold.phaseLabel == "inactive")
        #expect(log.events == ["first"])
    }

    @Test func quietHoldRejectsStaleTimerGenerationOnSecondStretch() async throws {
        let clock = ManualClock()
        let hold = QuietHold(owner: "test.quiet.race", delay: .seconds(2), clock: clock)
        let log = EventLog()

        // Stretch 1 starts (generation 1), resets to inactive, then stretch 2 starts (generation 2).
        hold.update(true) { log.events.append("stale-stretch-1") }
        #expect(hold.phase == .holding(generation: 1))
        hold.update(false) {}
        #expect(hold.phase == .inactive)
        hold.update(true) { log.events.append("stretch-2") }
        #expect(hold.phase == .holding(generation: 2))

        // Simulate stretch 1's already-claimed timer callback arriving on MainActor after stretch 2 began.
        hold.fireIfCurrent(generation: 1) { log.events.append("stale-stretch-1") }
        #expect(hold.phase == .holding(generation: 2), "stale timer must not reveal stretch 2 early")
        #expect(hold.held)
        #expect(log.events.isEmpty)

        // Stretch 2 fires once its own deadline completes.
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(2))
        for _ in 0..<200 where hold.phase != .shown { await Task.yield() }
        #expect(hold.phase == .shown)
        #expect(log.events == ["stretch-2"])
    }

    // MARK: ObservationDeadline

    @Test func observationDeadlineRejectsConcurrentReentryWithoutLeakingAndReleasesWatch() async {
        let flag = DeadlineFlag()
        let clock = ManualClock()
        let deadline = ObservationDeadline(owner: "test.deadline.reentry", clock: clock)
        #expect(deadline.phaseLabel == "idle")

        let first = Task { @MainActor in
            await deadline.until({ flag.ready }, limit: .seconds(3600))
        }
        for _ in 0..<200 where deadline.phaseLabel != "waiting" { await Task.yield() }
        #expect(deadline.phaseLabel == "waiting")

        // Second concurrent call returns immediately without replacing or leaking `first`'s continuation.
        await deadline.until({ false }, limit: .seconds(3600))
        #expect(deadline.phaseLabel == "waiting")

        flag.ready = true
        await first.value
        #expect(deadline.phaseLabel == "done")
        if case .done = deadline.phase {} else {
            Issue.record("expected `.done` so watch Task and continuation are released, got \(deadline.phaseLabel)")
        }

        // Subsequent call after `.done` returns immediately.
        await deadline.until({ false }, limit: .seconds(3600))
        #expect(deadline.phaseLabel == "done")
    }

    @Test func observationDeadlineExpiresOnManualClockAndHandlesTaskCancellation() async throws {
        let flag = DeadlineFlag()
        let clock = ManualClock()
        let timed = ObservationDeadline(owner: "test.deadline.timeout", clock: clock)
        let timedTask = Task { @MainActor in
            await timed.until({ flag.ready }, limit: .milliseconds(250))
        }
        try await clock.waitForSleeper()
        #expect(timed.phaseLabel == "waiting")
        clock.advance(by: .milliseconds(250))
        await timedTask.value
        #expect(timed.phaseLabel == "done")
        #expect(!flag.ready)

        // Parent Task cancellation resolves the wait without waiting for the deadline timer.
        let cancellable = ObservationDeadline(owner: "test.deadline.taskcancel", clock: ManualClock())
        let waitingTask = Task { @MainActor in
            await cancellable.until({ flag.ready }, limit: .seconds(3600))
        }
        for _ in 0..<200 where cancellable.phaseLabel != "waiting" { await Task.yield() }
        waitingTask.cancel()
        await waitingTask.value
        #expect(cancellable.phaseLabel == "done")
    }

    @Test func observationDeadlineCancelBeforeAndDuringWaitTransitionsToDone() async {
        let flag = DeadlineFlag()
        let preCancelled = ObservationDeadline(owner: "test.deadline.pre", clock: ManualClock())
        preCancelled.cancel()
        #expect(preCancelled.phaseLabel == "done")
        await preCancelled.until({ flag.ready }, limit: .seconds(3600))
        #expect(preCancelled.phaseLabel == "done")

        let active = ObservationDeadline(owner: "test.deadline.active", clock: ManualClock())
        let task = Task { @MainActor in
            await active.until({ flag.ready }, limit: .seconds(3600))
        }
        for _ in 0..<200 where active.phaseLabel != "waiting" { await Task.yield() }
        active.cancel()
        await task.value
        #expect(active.phaseLabel == "done")
    }

    /// Returns once `condition` holds, woken by each change of the observed values it reads: no poll and no count of
    /// yields. 200 yields were a guess at how many main-actor turns the work line needs to reach its second wait; with
    /// this suite's other tests on the main actor too it needed more, and the test failed on its own
    /// (`targetsHiddenAtTheirTurn` is observed so that a test waits for it this way, `WorkLine`).
    static func untilObserved(_ condition: @escaping @MainActor () -> Bool) async {
        while !condition() {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = condition() } onChange: { continuation.resume() }
            }
        }
    }

    @Test func observationDeadlineAndWorkLinePreserveUncancellableWaitWithoutBusySpinning() async {
        let flag = DeadlineFlag()
        let deadline = ObservationDeadline(owner: "test.deadline.uncancellable", clock: ManualClock())
        let deadlineTask = Task { @MainActor in
            await deadline.until({ flag.ready }, limit: .seconds(3600), honorsTaskCancellation: false)
        }
        for _ in 0..<200 where deadline.phaseLabel != "waiting" { await Task.yield() }
        #expect(deadline.phaseLabel == "waiting")
        deadlineTask.cancel()
        for _ in 0..<10 { await Task.yield() }
        #expect(deadline.phaseLabel == "waiting", "honorsTaskCancellation: false must keep waiting past parent cancellation")
        flag.ready = true
        await deadlineTask.value
        #expect(deadline.phaseLabel == "done")

        let line = WorkLine<Int>()
        let listed = DeadlineFlag()
        listed.ready = true
        // The earlier work hides the target only after the line has first read it. Main-actor tasks start in the
        // order they were made, so the earlier one ran first and hid it before the line looked: the wait then never
        // reached its hidden-at-its-turn loop and targetsHiddenAtTheirTurn stayed 0 (red at feat-cmux-next 21fdf690).
        let asked = DeadlineFlag()
        let earlier = Task { @MainActor in
            let waitDeadline184 = ContinuousClock.now + .seconds(60)
            while !asked.ready, ContinuousClock.now < waitDeadline184 { await Task.yield() }
            if !asked.ready { Issue.record("timed out after 60 s waiting for: !asked.ready") }
            listed.ready = false
            return 0
        }
        let lineTask = Task { @MainActor in
            await line.waitForTarget(after: earlier, listed: { asked.ready = true; return listed.ready }, mayReturn: { true },
                                     limit: .seconds(600), owner: "test.workline.cancelled")
        }
        await Self.untilObserved { line.targetsHiddenAtTheirTurn > 0 }
        #expect(line.targetsHiddenAtTheirTurn == 1)
        lineTask.cancel()
        for _ in 0..<10 { await Task.yield() }
        #expect(line.targetsHiddenAtTheirTurn == 1,
                "cancelled WorkLine.waitForTarget must stay suspended instead of busy-spinning")
        listed.ready = true
        let found = await lineTask.value
        #expect(found && line.targetsHiddenAtTheirTurn == 1)
    }

    @Test func observationEvaluationBudgetReleasesAndResumesWhenBudgetDroppedMidHold() async {
        let clock = SpareClock()
        let holder = BudgetHolder()
        let runner: ObservationEvaluationBudget = {
            let created = MainFrameBudget(uptimeNanos: clock.read)
            _ = created.beginMotionHold(reason: "drop-mid-wait", maxDurationNanos: 60_000_000_000)
            holder.budget = created
            return ObservationEvaluationBudget(budget: created)
        }()
        weak var weakBudget = holder.budget
        let waiterCount = { holder.budget?.motionHold.waiters.count ?? 0 }
        let site = ObservationSite(fileID: #fileID, line: #line)
        let waiter = Task { @MainActor in
            await runner.waitUntilMayEvaluate(at: site)
            holder.resumed = true
        }
        for _ in 0..<200 where waiterCount() == 0 { await Task.yield() }
        #expect(waiterCount() == 1 && !holder.resumed)

        holder.budget = nil
        #expect(weakBudget == nil, "suspended waitUntilMayEvaluate must not retain MainFrameBudget across await")
        await waiter.value
        #expect(holder.resumed, "dropping the last external MainFrameBudget reference must resume waitUntilMayEvaluate immediately")
    }

    // MARK: IdleSpare

    @Test func idleSpareLifecycleAndGenerationGuard() {
        let clock = SpareClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let work = MainWorkScheduler.testing(budget: budget) { _ in SpareFakeLink() }
        var makeCount = 0
        var returnNil = false
        let spare = IdleSpare<Int>(owner: "test.spare", on: work) {
            makeCount += 1
            return returnNil ? nil : makeCount
        }

        #expect(spare.phaseLabel == "empty")
        #expect(spare.isWanted && spare.ready == nil)

        // Queue generation 1, toggle unwanted -> wanted, queue generation 2: stale generation 1 must not build.
        spare.fill()
        #expect(spare.phaseLabel == "making")
        spare.isWanted = false
        #expect(spare.phaseLabel == "unwanted" && !spare.isWanted)
        spare.fill()
        #expect(spare.phaseLabel == "unwanted", "fill while unwanted does nothing")
        spare.isWanted = true
        #expect(spare.phaseLabel == "empty")
        spare.fill()
        if case .making(let gen) = spare.phase {
            #expect(gen == 2)
        } else {
            Issue.record("expected `.making(generation: 2)`, got \(spare.phaseLabel)")
        }

        let step = 1.0 / 60
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1.0, refreshInterval: step)
        #expect(makeCount == 1, "stale generation 1 closure must be ignored")
        #expect(spare.phaseLabel == "ready")
        #expect(spare.ready == 1)

        // take() yields value and returns to `.empty`.
        #expect(spare.take() == 1)
        #expect(spare.phaseLabel == "empty" && spare.ready == nil && spare.take() == nil)

        // make() returning nil leaves slot `.empty`.
        returnNil = true
        spare.fill()
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1.0 + step, refreshInterval: step)
        #expect(makeCount == 2)
        #expect(spare.phaseLabel == "empty" && spare.ready == nil)
    }

    @Test func idleSparePreservesReadyValueAsParkedWhenMarkedUnwanted() {
        let clock = SpareClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let work = MainWorkScheduler.testing(budget: budget) { _ in SpareFakeLink() }
        var makeCount = 0
        let spare = IdleSpare<String>(owner: "test.spare.parked", on: work) {
            makeCount += 1
            return "v\(makeCount)"
        }

        let step = 1.0 / 60
        spare.fill()
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1.0, refreshInterval: step)
        #expect(spare.phaseLabel == "ready" && spare.ready == "v1")

        // Workspace parks: already-built spare stays retained as `.parked`.
        spare.isWanted = false
        #expect(spare.phaseLabel == "parked")
        #expect(!spare.isWanted)
        #expect(spare.ready == "v1")

        // Workspace unparks: restores `.ready` without rebuilding.
        spare.isWanted = true
        #expect(spare.phaseLabel == "ready" && spare.ready == "v1")
        spare.fill()
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1.0 + step, refreshInterval: step)
        #expect(makeCount == 1)

        // Taking from `.parked` returns the value and keeps `isWanted == false` (`.unwanted`).
        spare.isWanted = false
        #expect(spare.take() == "v1")
        #expect(spare.phaseLabel == "unwanted" && !spare.isWanted && spare.ready == nil)

        // Dropping from `.parked` clears the value and stays `.unwanted`.
        spare.isWanted = true
        spare.fill()
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1.0 + 2 * step, refreshInterval: step)
        spare.isWanted = false
        spare.drop()
        #expect(spare.phaseLabel == "unwanted" && spare.ready == nil)
    }

    @Test func idleSpareDiscardsValueWhenMakeTurnsUnwantedReentrantly() {
        let clock = SpareClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let work = MainWorkScheduler.testing(budget: budget) { _ in SpareFakeLink() }
        let holder = SpareHolder()
        let spare = IdleSpare<String>(owner: "test.spare.reentrant", on: work) {
            holder.spare?.isWanted = false
            return "discard-me"
        }
        holder.spare = spare

        spare.fill()
        clock.advance(ms: 16.7)
        work.frameDidFire(timestamp: 1, refreshInterval: 1.0 / 60)
        #expect(spare.phaseLabel == "unwanted")
        #expect(spare.ready == nil && !spare.isWanted)
    }
}

@MainActor private final class EventLog {
    var events: [String] = []
}

@MainActor @Observable private final class DeadlineFlag {
    var ready = false
}

@MainActor private final class SpareHolder {
    weak var spare: IdleSpare<String>?
}

@MainActor private final class BudgetHolder {
    var budget: MainFrameBudget?
    var resumed = false
}

@MainActor private final class SpareClock {
    private var now: UInt64 = 1_000_000_000
    var read: () -> UInt64 { { [self] in self.now } }
    func advance(ms: Double) { now += UInt64((ms * 1_000_000).rounded()) }
}

@MainActor private final class SpareFakeLink: FrameLink {
    var isPaused = false
    func invalidate() {}
}
