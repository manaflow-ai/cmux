public import Foundation
import CmuxNextSignposts
import Darwin

/// The one main-thread scheduler's per-frame budget (plans/cmux-next/main-thread-budget.md).
///
/// The main thread does input dispatch, the minimal mutation of visible state and the Core
/// Animation commit; everything else runs off it. What the app still schedules there runs as a
/// task of a ``MainWorkClass``. Frame-locked work (``MainWorkClass/frame``) and injected input run
/// unbudgeted. The budgeted classes (visible, automation, background) run in priority order: a
/// frame's visible updates before its automation work, before background work.
///
/// The budget protects two things, and only those: a person's pending input and the frame.
/// - While a key or a click is pending (``InputPendingSource``, or an injected key queued on
///   ``MainTaskBoard``), every budgeted class yields, so the input is dispatched before the
///   batch; under input each class keeps to its own share (``Budgets``) of the frame.
/// - With no input pending, a class whose own share is spent may use the time the other classes
///   left (idle-time scheduling): the frame's scheduled work stops at ``Budgets/total``. Input is
///   checked again before every task, so a key that arrives during the batch stops it at the next
///   task.
/// - What the scheduled work makes AppKit and Core Animation do at the end of the pass (layout,
///   display, the commit: the run loop's before-waiting phase, ``RenderPassMeter``) is charged
///   too: the frame's scheduled work stops at ``Budgets/passTarget`` minus the last render pass
///   (``noteRenderPass(nanos:)``), when that is below ``Budgets/total``. So requests whose commits
///   are expensive run fewer per frame, and a pass stays under the 8 ms stall target.
///
/// Two rules keep changes moving without starving behind a busy main thread:
/// - when neither motion hold nor pending input is active, the first task of a class in a frame runs
///   (except `.automation` and `.background`, which defer when the last render pass already spent
///   ``Budgets/passTarget`` until a lighter pass or ``Budgets/idleTimeout``);
/// - a class that yielded to input in one frame does not yield again in the next one (a person
///   typing at 30 keys a second still keeps its own share while frame budget remains).
///
/// Background work is idle work (Chrome's idle tasks): nobody sees it this frame, so it runs only in
/// a frame with idle time, one that came on time after the frame before it (no missed refresh) after a
/// render pass under half a refresh. A switch, a Cmd-N or a sidebar insert leaves a few late frames
/// behind its first frame (its commit, the content's layout); a spare made in them (the next Cmd-N's
/// workspace view, 3 ms a step) made each of them later still. It never waits longer than
/// ``Budgets/idleTimeout`` in a row (Chrome's idle task timeout): under constant load it still moves.
///
/// This is batching to the display cadence, not a throttle: work over budget runs on the next
/// frame, never later. The app builds one at its composition root and hands it to the one
/// ``MainWorkScheduler``, whose single display link opens the budget's window once per frame.
///
/// Every task it runs, of any class, adds its own time to its owner's record (``ownerTimes``: count, p50 / p95 / p99,
/// max; `debug.main_budget`'s `owners`), always on, with no allocation on the task's path.
///
/// ```swift
/// // A budgeted batch drains its queued work one task at a time:
/// while let work = queue.first, budget.mayRun(.visible) {
///     budget.run(.visible, owner: owner) { work() }   // owner: interned when the queue was built
/// }
/// ```
@MainActor
public final class MainFrameBudget {
    /// The board the stall watchdog reads.
    public let board: MainTaskBoard
    public let budgets: Budgets
    public private(set) var stats = Stats()
    /// Every task's own time by owner, always on (``ownerTimes``, plans/cmux-next/main-thread-scheduling.md G3).
    let taskTimes = MainTaskTimes(capacity: MainFrameBudget.ownerTimesCapacity)
    private let input: any InputPendingSource
    let uptimeNanos: () -> UInt64
    private let signposts: Bool
    // Frame window.
    private var windowStart: UInt64 = 0
    private var windowLength: UInt64 = 16_666_667
    private var lastTimestamp: CFTimeInterval?
    /// The previous display tick's time while the link runs (nil once it stops, and after a
    /// synthesized frame): what tells a late frame.
    private var lastTickTimestamp: CFTimeInterval?
    /// This frame came more than one and a half refreshes after the one before it: the main thread
    /// had no idle time, so background work waits.
    private var frameIsLate = false
    /// Since when background work has waited for a frame with idle time (nil: it is not waiting).
    private var idleWaitStart: UInt64?
    /// Background work asked to run in this window (a wait ends when it stops asking).
    private var backgroundAsked = false
    /// The current window was opened by a task outside any tick (an idle queue's request).
    private var windowOpenedOffTick = false
    /// Set by the ``MainWorkScheduler``'s frame scheduler while its display link runs: its ticks
    /// own the window, so a task outside a tick never opens one (it would give a run loop pass a
    /// second budget, and roll the input-yield memory between two real frames).
    var tickOwnsWindow = false {
        // The link stopped: a render pass measured under it is not charged to a later window.
        didSet {
            guard !tickOwnsWindow else { return }
            renderSinceRoll = 0
            lastTickTimestamp = nil
            frameIsLate = false
        }
    }
    private var spent: [UInt64] = [0, 0, 0]
    /// Time the pending-input checks took in this window: scheduled-work overhead, counted in the
    /// frame's total like a task's time.
    private var checkSpent: UInt64 = 0
    private var ranThisFrame: [Bool] = [false, false, false]
    private var yieldedLastFrame: [Bool] = [false, false, false]
    private var yieldedThisFrame: [Bool] = [false, false, false]
    private let totalNanos: UInt64
    private let passTargetNanos: UInt64
    let idleTimeoutNanos: UInt64
    /// Background work waits for the launch (CMUX-629): ``holdBackgroundForLaunch()``, ``releaseLaunchHold()``.
    public internal(set) var holdsBackgroundForLaunch = false
    /// Active motion quiet window holds and render-exhaustion wait tracking (`MainFrameBudget+MotionHold`).
    var motionHold = MotionHoldState()
    /// The longest render pass since the window opened (charged to the next window).
    private var renderSinceRoll: UInt64 = 0
    /// The render pass this window is charged with.
    private var renderCharge: UInt64 = 0
    private var sequence: UInt32 = 0
    var open: [OpenTask] = []
    /// The input check's last answer and when (a frame asks several times; the answer is reused
    /// for a quarter millisecond).
    private var inputAnswer: (at: UInt64, pending: Bool) = (0, false)

    /// - Parameters:
    ///   - budgets: Per-class budgets (default: the measured split in ``Budgets``).
    ///   - input: The pending-input check (the app: ``SessionInputPending``; tests: a fake).
    ///   - board: Where the running task is published for the watchdog.
    ///   - signposts: Whether each task opens a `stall.main_task` interval (the app: true).
    ///   - uptimeNanos: The clock (`CLOCK_UPTIME_RAW` nanoseconds); tests inject one they move.
    public init(budgets: Budgets = Budgets(), input: any InputPendingSource = NoInputPending(), board: MainTaskBoard = MainTaskBoard(),
                signposts: Bool = false, uptimeNanos: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }) {
        self.budgets = budgets
        totalNanos = Self.nanos(budgets.total)
        passTargetNanos = Self.nanos(budgets.passTarget)
        idleTimeoutNanos = Self.nanos(budgets.idleTimeout)
        self.input = input
        self.board = board
        self.signposts = signposts
        self.uptimeNanos = uptimeNanos
    }

    /// Starts a display frame's budget window: the ``MainWorkScheduler``'s one link calls it at
    /// each tick (a second call for the same timestamp keeps the window). A window a task opened
    /// outside any tick less than one refresh period ago (an idle queue's request just before the
    /// link's first tick) is kept as this frame's, so one run loop pass never gets two budgets.
    ///
    /// - Parameters:
    ///   - timestamp: The display link's frame time; nil for a synthesized (stalled) frame.
    ///   - refreshInterval: The display's refresh period in seconds, when known.
    public func beginFrame(timestamp: CFTimeInterval?, refreshInterval: Double?) {
        if let timestamp, timestamp == lastTimestamp { return }
        lastTimestamp = timestamp
        if let refreshInterval, refreshInterval > 0 { windowLength = UInt64(refreshInterval * 1_000_000_000) }
        // A frame more than one and a half refreshes after the previous tick: one at least was missed.
        if let timestamp, let previous = lastTickTimestamp, let refreshInterval, refreshInterval > 0 {
            frameIsLate = timestamp - previous > refreshInterval * 1.5
        } else { frameIsLate = false }
        lastTickTimestamp = timestamp
        if !motionHold.entries.isEmpty { _ = pruneMotionHolds(at: uptimeNanos()) }
        let now = uptimeNanos()
        if windowOpenedOffTick, now &- windowStart < windowLength {
            windowOpenedOffTick = false
            return
        }
        roll(at: now)
    }

    private func roll(at now: UInt64, offTick: Bool = false) {
        stats.frames += 1
        windowStart = now
        windowOpenedOffTick = offTick
        for index in spent.indices {
            stats.maxFrameNanos[index] = max(stats.maxFrameNanos[index], spent[index])
            spent[index] = 0
            ranThisFrame[index] = false
        }
        yieldedLastFrame = yieldedThisFrame
        yieldedThisFrame = [false, false, false]
        if !backgroundAsked { idleWaitStart = nil }
        backgroundAsked = false
        resetAutomationRenderWaitOnRoll()
        checkSpent = 0
        renderCharge = renderSinceRoll
        renderSinceRoll = 0
    }

    /// Records one render pass (the main run loop's before-waiting phase: layout, display and the
    /// Core Animation commit), in nanoseconds. The longest pass since a window opened is charged to
    /// the next window: its scheduled work stops at ``Budgets/passTarget`` minus that pass.
    public func noteRenderPass(nanos: UInt64) {
        renderSinceRoll = max(renderSinceRoll, nanos)
        stats.renderPasses += 1
        stats.maxRenderPassNanos = max(stats.maxRenderPassNanos, nanos)
    }

    /// The scheduled work this window may hold in all: ``Budgets/total``, less what the last render
    /// pass took past the rest of ``Budgets/passTarget``.
    private var scheduledLimitNanos: UInt64 {
        let left = passTargetNanos > renderCharge ? passTargetNanos - renderCharge : 0
        return min(totalNanos, left)
    }

    /// Whether a task of `workClass` may start now. Unbudgeted classes always may. While a motion
    /// quiet window is active (``isMotionHeld``), every budgeted class yields. While input is pending,
    /// a budgeted class yields unless it yielded last frame (and then runs only within its share and
    /// remaining frame limit, without bypassing them for the first task). When the prior render pass
    /// consumed ``Budgets/passTarget`` (`scheduledLimitNanos == 0`), `.background` and `.automation`
    /// defer until a lighter pass or ``Budgets/idleTimeout``; `.visible` keeps its first task when
    /// idle of input and motion.
    public func mayRun(_ workClass: MainWorkClass) -> Bool { mayRun(workClass, recordIdle: true) }

    func mayRun(_ workClass: MainWorkClass, recordIdle: Bool) -> Bool {
        guard let index = Self.index(workClass), let budget = budgets.budget(workClass) else { return true }
        if workClass == .background, holdsBackgroundForLaunch {
            stats.heldForLaunch += 1
            return false
        }
        if !motionHold.entries.isEmpty, pruneMotionHolds(at: uptimeNanos()) {
            stats.heldForMotion += 1
            return false
        }
        let now = uptimeNanos()
        // Outside any running link tick or open task, a window older than one refresh is closed.
        if open.isEmpty, !tickOwnsWindow, now &- windowStart >= windowLength { roll(at: now, offTick: true) }
        let pending = inputPending(now)
        if pending, !yieldedLastFrame[index] {
            if !yieldedThisFrame[index] { stats.yieldedToInput[index] += 1 }
            yieldedThisFrame[index] = true
            return false
        }
        if workClass == .background, !hasIdleTime(now) {
            stats.waitedForIdleFrame += 1
            return false
        }
        let limit = scheduledLimitNanos
        let ran = index == 1 && hasUnconsumedFirstAutomation ? false : ranThisFrame[index]
        if workClass == .automation, !hasAutomationRenderRoom(now, limit: limit, ran: ran) {
            stats.deferredOverBudget[index] += 1
            return false
        }
        if !pending, !ran { return true }
        let underLimit = frameSpentNow(now) < limit
        if underLimit, spentNow(index, workClass: workClass, now: now) < Self.nanos(budget) { return true }
        // Idle time: nothing a person waits on is pending, so the share only orders the classes.
        if !pending, underLimit {
            if recordIdle { stats.idleTasks[index] += 1 }
            return true
        }
        stats.deferredOverBudget[index] += 1
        return false
    }

    /// Whether this frame has idle time for background work: on time with last render pass under half
    /// a refresh (at most `passTarget`), or after waiting ``Budgets/idleTimeout`` (at most one task).
    private func hasIdleTime(_ now: UInt64) -> Bool {
        backgroundAsked = true
        if !frameIsLate, renderCharge < min(passTargetNanos, windowLength / 2) {
            idleWaitStart = nil
            return true
        }
        if ranThisFrame[2] { return false }
        guard let since = idleWaitStart else {
            idleWaitStart = now
            return false
        }
        return now &- since >= idleTimeoutNanos
    }

    /// Runs one task of `workClass` for `owner`: publishes it on ``board`` (the watchdog names it
    /// in a stall), opens a `stall.main_task` signpost, charges its time to the class's frame
    /// budget, and reports it when it alone ran past that budget (`stall.over_budget`, the board's
    /// over-budget sink). Call ``mayRun(_:)`` first for a budgeted class.
    ///
    /// Tasks nest: a task run inside another (a queued control request inside the control batch)
    /// is published and charged as itself, and its time is taken out of the outer task's, so each
    /// class pays only for its own work and ``mayRun(_:)`` inside a task sees the time spent so far.
    ///
    /// - Parameters:
    ///   - workClass: The task's class.
    ///   - owner: Its owner, interned on this budget's ``board`` when the queue or method was built
    ///     (``MainTaskBoard/owner(_:)``), so starting the task takes no lock.
    ///   - body: The task.
    /// - Returns: What `body` returns.
    @discardableResult
    public func run<T>(_ workClass: MainWorkClass, owner: MainTaskOwner, _ body: () throws -> T) rethrows -> T {
        sequence &+= 1
        let index = Self.index(workClass)
        let firstAutomation = index == 1 && !ranThisFrame[1]
        let task = OpenTask(workClass: workClass, owner: owner, sequence: sequence, start: uptimeNanos(),
                            budgetNanos: budgets.budget(workClass).map(Self.nanos) ?? 0, wasFirstAutomationInFrame: firstAutomation)
        if let index {
            if index == 1, !firstAutomation { markAutomationChildStarted() }
            ranThisFrame[index] = true
            if index == 2 { idleWaitStart = nil }
        }
        open.append(task)
        board.begin(workClass, owner: owner.index, sequence: task.sequence, startNanos: task.start, budgetNanos: task.budgetNanos)
        let interval = signposts ? Signposter.stall.begin(.stallMainTask, taskClass: workClass.description, owner: owner.name) : nil
        defer {
            if let interval { Signposter.stall.end(.stallMainTask, interval) }
            finish(index: index)
        }
        return try body()
    }

    /// Runs one task that arrived on its own, not from a budgeted queue that asked ``mayRun(_:)`` (an
    /// `ObservationStream` re-evaluation after a change, ``ObservationEvaluationBudget``), as
    /// ``run(_:owner:_:)`` does. Outside any task, while no budgeted link runs, a window older than one
    /// frame is closed first, as ``mayRun(_:)`` closes it: on an idle app, evaluations seconds apart are
    /// charged to their own frames, not summed into one old window.
    @discardableResult
    public func runArrived<T>(_ workClass: MainWorkClass, owner: MainTaskOwner, _ body: () throws -> T) rethrows -> T {
        let now = uptimeNanos()
        if open.isEmpty, !tickOwnsWindow, now &- windowStart >= windowLength { roll(at: now, offTick: true) }
        return try run(workClass, owner: owner, body)
    }

    private func finish(index: Int?) {
        let end = uptimeNanos()
        guard let task = open.popLast() else { return }
        if task.wasFirstAutomationInFrame { motionHold.automationRenderWaitStart = nil }
        let elapsed = end &- task.start
        let own = elapsed > task.childNanos ? elapsed - task.childNanos : 0
        if !open.isEmpty { open[open.count - 1].childNanos &+= elapsed }
        // Every class, the unbudgeted frame and input tasks too: the store drain is one (G4).
        taskTimes.record(owner: task.owner.index, nanos: own)
        var over = false
        if let index {
            spent[index] &+= own
            stats.tasks[index] += 1
            stats.maxTaskNanos[index] = max(stats.maxTaskNanos[index], own)
            if own > task.budgetNanos {
                over = true
                stats.overBudgetTasks[index] += 1
                if signposts {
                    Signposter.stall.event(.stallOverBudget, "class=\(task.workClass) owner=\(task.owner.name) ms=\(Self.milliseconds(own)) budget_ms=\(Self.milliseconds(task.budgetNanos))")
                }
            }
        }
        board.end(MainTaskBoard.Task(workClass: task.workClass, owner: task.owner.name, sequence: task.sequence, startNanos: task.start,
                                     budgetNanos: task.budgetNanos), durationNanos: own, overBudget: over)
        // The outer task runs again: the watchdog names it.
        if let outer = open.last {
            board.begin(outer.workClass, owner: outer.owner.index, sequence: outer.sequence, startNanos: outer.start,
                        budgetNanos: outer.budgetNanos, notify: false)
        }
    }

    /// One task that started and has not returned.
    struct OpenTask {
        var workClass: MainWorkClass
        var owner: MainTaskOwner
        var sequence: UInt32
        var start: UInt64
        var budgetNanos: UInt64
        var childNanos: UInt64 = 0 // time spent in nested tasks
        var wasFirstAutomationInFrame = false
        var hadAutomationChild = false
    }

    /// What `workClass` spent this frame, its open tasks' time so far included.
    private func spentNow(_ index: Int, workClass: MainWorkClass, now: UInt64) -> UInt64 {
        var total = spent[index]
        for task in open where task.workClass == workClass {
            let elapsed = now &- task.start
            total &+= elapsed > task.childNanos ? elapsed - task.childNanos : 0
        }
        return total
    }

    /// What every budgeted class spent this frame, open tasks included (each task's own time),
    /// plus the pending-input checks.
    private func frameSpentNow(_ now: UInt64) -> UInt64 {
        var total = spent.reduce(0, &+) &+ checkSpent
        for task in open where task.workClass.isBudgeted {
            let elapsed = now &- task.start
            total &+= elapsed > task.childNanos ? elapsed - task.childNanos : 0
        }
        return total
    }

    /// Clears the counters (`debug.main_budget reset`).
    public func resetStats() {
        stats = Stats()
        taskTimes.reset()
    }

    private func inputPending(_ now: UInt64) -> Bool {
        if board.pendingInputCount > 0 { return true }
        if now &- inputAnswer.at < 250_000 { return inputAnswer.pending }
        let pending = input.hasPendingInput(uptime: TimeInterval(now) / 1_000_000_000)
        let took = uptimeNanos() &- now
        stats.inputChecks += 1
        stats.maxInputCheckNanos = max(stats.maxInputCheckNanos, took)
        // A check inside a task is already in that task's time.
        if open.isEmpty { checkSpent &+= took }
        // Stamped when the check *finished*, never when it began: the 250 us window is there to
        // stop a costly check from running again inside one frame, so timing it from the start
        // means a check that costs more than the window leaves its own answer already expired, and
        // every later call in that frame pays for another one. The cost of the thing a gate
        // suppresses is never the quantity the gate compares (hq docs/handbook
        // latency-gate-its-own-slowness-switches-off.md).
        inputAnswer = (now &+ took, pending)
        return pending
    }
}
