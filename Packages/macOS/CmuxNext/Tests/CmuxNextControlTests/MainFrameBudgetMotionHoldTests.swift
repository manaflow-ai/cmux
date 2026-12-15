import CmuxNextWakeups
import Foundation
import Testing

/// Motion quiet windows and tightened first-task bypass rules on ``MainFrameBudget`` and ``FrameBatchQueue``.
/// Isolated per-test budgets (tests touching global ``ObservationSite/evaluations`` / ``MainFrameBudget/live``
/// live in serialized ``ObservationStreamSchedulingTests``).
@MainActor @Suite(.timeLimit(.minutes(1))) struct MainFrameBudgetMotionHoldTests {
    @Test func motionHoldBlocksAllBudgetedClassesIncludingFirstTaskAndAllowsUnbudgeted() {
        let clock = MotionHoldClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let scheduler = MainWorkScheduler.testing(budget: budget) { _ in MotionHoldFakeLink() }
        let frameQueue = FrameBatchQueue(owner: "spring", scheduler: scheduler.frames)
        let visibleQueue = FrameBatchQueue(owner: "rows", budgeted: .visible, on: scheduler)
        let automationQueue = FrameBatchQueue(owner: "cli", budgeted: .automation, on: scheduler)
        let backgroundQueue = FrameBatchQueue(owner: "spare", budgeted: .background, on: scheduler)

        let token = budget.beginMotionHold(reason: "pane-split")
        #expect(budget.isMotionHeld)
        #expect(budget.motionHoldCount == 1)
        #expect(budget.motionHoldReasons == ["pane-split"])

        let step = 1.0 / 60
        budget.beginFrame(timestamp: 1.0, refreshInterval: step)
        #expect(budget.mayRun(.input), "input is unbudgeted and never held")
        #expect(budget.mayRun(.frame), "frame work is unbudgeted and never held")
        #expect(!budget.mayRun(.visible), "visible first task must not bypass motion hold")
        #expect(!budget.mayRun(.automation), "automation first task must not bypass motion hold")
        #expect(!budget.mayRun(.background), "background first task must not bypass motion hold")
        #expect(budget.stats.heldForMotion == 3)

        var ran: [String] = []
        frameQueue.enqueue { ran.append("frame") }
        visibleQueue.enqueue { ran.append("visible") }
        automationQueue.enqueue { ran.append("automation") }
        backgroundQueue.enqueue { ran.append("background") }

        clock.advance(ms: 16.7)
        scheduler.frameDidFire(timestamp: 1.0 + step, refreshInterval: step)
        #expect(ran == ["frame"], "only unbudgeted frame work runs during an active motion hold")
        #expect(visibleQueue.count == 1 && automationQueue.count == 1 && backgroundQueue.count == 1)

        budget.endMotionHold(token)
        #expect(!budget.isMotionHeld)
        clock.advance(ms: 16.7)
        scheduler.frameDidFire(timestamp: 1.0 + 2 * step, refreshInterval: step)
        #expect(ran == ["frame", "visible", "automation", "background"])
    }

    @Test func nestedMotionHoldsStayHeldUntilAllTokensEndAndNotifyOnce() {
        let clock = MotionHoldClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        var endedCount = 0
        var waiterOrder: [Int] = []
        budget.onMotionHoldEnded = { endedCount += 1 }

        let first = budget.beginMotionHold(reason: "split")
        let second = budget.beginMotionHold(reason: "zoom")
        #expect(budget.motionHoldCount == 2)
        #expect(budget.motionHoldReasons == ["split", "zoom"])

        let waiter1 = budget.whenMotionHoldEnds { waiterOrder.append(1) }
        let cancelled = budget.whenMotionHoldEnds { waiterOrder.append(99) }
        let waiter2 = budget.whenMotionHoldEnds { waiterOrder.append(2) }
        #expect(waiter1 != nil && cancelled != nil && waiter2 != nil)
        if let cancelled { budget.cancelMotionHoldWaiter(cancelled) }

        budget.endMotionHold(UUID())
        budget.endMotionHold(first)
        budget.endMotionHold(first)
        #expect(budget.isMotionHeld)
        #expect(budget.motionHoldCount == 1)
        #expect(budget.motionHoldReasons == ["zoom"])
        #expect(endedCount == 0 && waiterOrder.isEmpty)

        budget.endMotionHold(second)
        budget.endMotionHold(second)
        #expect(!budget.isMotionHeld)
        #expect(endedCount == 1)
        #expect(waiterOrder == [1, 2], "one-shot waiters drain once in FIFO order, skipping cancelled entries")

        var ranImmediately = false
        let immediateToken = budget.whenMotionHoldEnds { ranImmediately = true }
        #expect(immediateToken == nil && ranImmediately)
    }

    @Test func expiredHoldTokensAutoReleaseUsingInjectedClock() {
        let clock = MotionHoldClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        var endedCount = 0
        budget.onMotionHoldEnded = { endedCount += 1 }

        // Zero-duration token never holds.
        _ = budget.beginMotionHold(reason: "zero", maxDurationNanos: 0)
        #expect(!budget.isMotionHeld)
        #expect(endedCount == 0)

        _ = budget.beginMotionHold(reason: "long", maxDurationNanos: 500_000_000)
        clock.advance(ms: 100)
        _ = budget.beginMotionHold(reason: "short", maxDurationNanos: 200_000_000)
        #expect(budget.motionHoldCount == 2)

        // At t=299ms both remain active.
        clock.advance(ms: 199)
        #expect(budget.isMotionHeld)
        #expect(budget.motionHoldCount == 2)
        #expect(endedCount == 0)

        // At t=300ms "short" expires, "long" stays active until t=500ms.
        clock.advance(ms: 1)
        #expect(budget.isMotionHeld)
        #expect(budget.motionHoldReasons == ["long"])
        #expect(endedCount == 0)

        // At t=500ms "long" expires via beginFrame pruning and wakes callbacks once.
        clock.advance(ms: 200)
        budget.beginFrame(timestamp: 1, refreshInterval: 1.0 / 60)
        #expect(!budget.isMotionHeld)
        #expect(endedCount == 1)
        #expect(budget.mayRun(.visible))
    }

    @Test func firstTaskBypassDoesNotForceStartUnderPendingInput() {
        let clock = MotionHoldClock()
        let input = MotionHoldFakeInput()
        let budget = MainFrameBudget(input: input, uptimeNanos: clock.read)
        input.pending = true

        budget.beginFrame(timestamp: 1, refreshInterval: 1.0 / 60)
        #expect(!budget.mayRun(.visible))
        #expect(!budget.mayRun(.automation))

        // Frame 2: both yielded last frame, so visible runs within its budget.
        // Once visible burns the entire 4 ms frame limit, automation must NOT force-start its first task under input.
        clock.advance(ms: 17)
        budget.beginFrame(timestamp: 2, refreshInterval: 1.0 / 60)
        #expect(budget.mayRun(.visible))
        budget.run(.visible, owner: budget.board.owner("rows")) { clock.advance(ms: 4.5) }
        #expect(!budget.mayRun(.automation), "automation first task must not run past frame limit while input is pending")

        // When renderCharge already consumed passTarget (scheduledLimitNanos == 0), pending input also blocks visible's first task.
        budget.noteRenderPass(nanos: 10_000_000)
        clock.advance(ms: 17)
        budget.beginFrame(timestamp: 3, refreshInterval: 1.0 / 60)
        #expect(!budget.mayRun(.visible))
        budget.noteRenderPass(nanos: 10_000_000)
        clock.advance(ms: 17)
        budget.beginFrame(timestamp: 4, refreshInterval: 1.0 / 60)
        #expect(!budget.mayRun(.visible), "visible must not force-start past exhausted passTarget while input is pending")
    }

    @Test func batchQueueStopsMidDrainWhenTaskBeginsMotionHold() {
        let clock = MotionHoldClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let scheduler = MainWorkScheduler.testing(budget: budget) { _ in MotionHoldFakeLink() }
        let queue = FrameBatchQueue(owner: "work", budgeted: .visible, on: scheduler)
        var token: UUID?
        var ran: [Int] = []
        queue.enqueue {
            ran.append(0)
            token = budget.beginMotionHold(reason: "mid-drain")
        }
        queue.enqueue { ran.append(1) }
        queue.enqueue { ran.append(2) }

        scheduler.frameDidFire(timestamp: 1, refreshInterval: 1.0 / 60)
        #expect(ran == [0])
        #expect(queue.count == 2)

        if let token { budget.endMotionHold(token) }
        clock.advance(ms: 17)
        scheduler.frameDidFire(timestamp: 2, refreshInterval: 1.0 / 60)
        #expect(ran == [0, 1, 2])
    }

    @Test func automationAndBackgroundRecoverAfterIdleTimeoutWhenRenderPassExhaustsBudget() {
        let clock = MotionHoldClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let scheduler = MainWorkScheduler.testing(budget: budget) { _ in MotionHoldFakeLink() }
        let automationOwner = budget.board.owner("cli")
        let backgroundQueue = FrameBatchQueue(owner: "spare", budgeted: .background, on: scheduler)
        var bgRan: [Int] = []
        var autoRan: [Int] = []
        var currentFrame = 0
        var visibleFirstAllowed = 0
        var time = 1.0
        for _ in 0..<5 {
            backgroundQueue.enqueue { bgRan.append(currentFrame) }
        }
        budget.beginFrame(timestamp: time, refreshInterval: 1.0 / 60)

        for frame in 1...20 {
            currentFrame = frame
            budget.noteRenderPass(nanos: 9_000_000)
            clock.advance(ms: 40)
            time += 0.040
            scheduler.frameDidFire(timestamp: time, refreshInterval: 1.0 / 60)
            if budget.mayRun(.visible) { visibleFirstAllowed += 1 }
            if budget.mayRun(.automation) {
                budget.run(.automation, owner: automationOwner) { clock.advance(ms: 0.2) }
                autoRan.append(frame)
                #expect(!budget.mayRun(.automation), "at most one anti-starvation automation task per exhausted frame")
            }
        }
        #expect(visibleFirstAllowed == 20, "visible stays responsive without input or motion hold")
        #expect(autoRan == [9, 18], "automation deferred past passTarget runs after idleTimeout: \(autoRan)")
        #expect(bgRan == [9, 18], "FrameBatchQueue runs exactly one background task per idleTimeout with a standing backlog: \(bgRan)")
        #expect(backgroundQueue.count == 3)
    }

    @Test func nestedAutomationDrainMakesProgressAfterIdleTimeoutUnderExhaustedRenderPasses() {
        let clock = MotionHoldClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        let scheduler = MainWorkScheduler.testing(budget: budget) { _ in MotionHoldFakeLink() }
        let automationQueue = FrameBatchQueue(owner: "Control.frames", budgeted: .automation, on: scheduler)
        let requestOwner = budget.board.owner("workspace.move")
        var queued = 5
        var currentFrame = 0
        var ranFrames: [Int] = []
        var poppedPerFrame: [Int] = []

        var time = 1.0
        budget.beginFrame(timestamp: time, refreshInterval: 1.0 / 60)
        for frame in 1...20 {
            currentFrame = frame
            if automationQueue.count == 0, queued > 0 {
                automationQueue.enqueue {
                    var popped = 0
                    while queued > 0, budget.mayRun(.automation) {
                        queued -= 1
                        popped += 1
                        budget.run(.automation, owner: requestOwner) { clock.advance(ms: 0.2) }
                    }
                    poppedPerFrame.append(popped)
                    ranFrames.append(currentFrame)
                }
            }
            budget.noteRenderPass(nanos: 9_000_000)
            clock.advance(ms: 40)
            time += 0.040
            scheduler.frameDidFire(timestamp: time, refreshInterval: 1.0 / 60)
        }
        #expect(ranFrames == [9, 18], "nested automation drain must recover after idleTimeout: \(ranFrames)")
        #expect(poppedPerFrame == [1, 1], "each admitted outer automation task must run exactly 1 nested request: \(poppedPerFrame)")
        #expect(queued == 3)
    }

    @Test func reentrantMotionHoldInExpiryWaiterKeepsBudgetHeldAndRefreshesClock() {
        let clock = MotionHoldClock()
        let budget = MainFrameBudget(uptimeNanos: clock.read)
        _ = budget.beginMotionHold(reason: "first", maxDurationNanos: 100_000_000)
        var secondToken: UUID?
        budget.whenMotionHoldEnds {
            secondToken = budget.beginMotionHold(reason: "reentrant", maxDurationNanos: 200_000_000)
        }

        clock.advance(ms: 100)
        #expect(!budget.mayRun(.visible), "re-entrant motion hold acquired inside expiry waiter must keep mayRun false")
        #expect(budget.isMotionHeld && budget.motionHoldReasons == ["reentrant"])
        #expect(secondToken != nil)
        if let secondToken { budget.endMotionHold(secondToken) }
        #expect(budget.mayRun(.visible))

        // If an expiry waiter advances the clock and rolls an off-tick window, beginFrame must refresh
        // `now` after pruning so `now &- windowStart` cannot underflow and roll a duplicate frame.
        let clock2 = MotionHoldClock()
        let budget2 = MainFrameBudget(uptimeNanos: clock2.read)
        budget2.beginFrame(timestamp: 1, refreshInterval: 1.0 / 60)
        let framesBefore = budget2.stats.frames
        _ = budget2.beginMotionHold(reason: "expiring", maxDurationNanos: 50_000_000)
        budget2.whenMotionHoldEnds {
            clock2.advance(ms: 25)
            _ = budget2.mayRun(.visible)
        }
        clock2.advance(ms: 50)
        budget2.beginFrame(timestamp: 2, refreshInterval: 1.0 / 60)
        #expect(budget2.stats.frames == framesBefore + 1,
                "beginFrame must refresh now after pruning motion holds to avoid unsigned underflow")
    }
}

@MainActor
private final class MotionHoldClock {
    private var now: UInt64 = 1_000_000_000
    var read: () -> UInt64 { { [self] in self.now } }
    func advance(ms: Double) { now += UInt64((ms * 1_000_000).rounded()) }
}

@MainActor
private final class MotionHoldFakeInput: InputPendingSource {
    var pending = false
    func hasPendingInput(uptime: TimeInterval) -> Bool { pending }
}

@MainActor
private final class MotionHoldFakeLink: FrameLink {
    var isPaused = false
    func invalidate() {}
}
