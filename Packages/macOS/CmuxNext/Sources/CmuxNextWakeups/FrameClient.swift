public import AppKit
import QuartzCore

/// One frame delivered to a ``FrameClient``.
public struct FrameTick: Sendable {
    /// Display-link time of this frame (CACurrentMediaTime base).
    public var timestamp: CFTimeInterval
    /// Seconds since the previous frame's vsync, clamped to 1/240...1/30: for benches and probes that pace by the
    /// refresh. Motion steps by ``frameElapsed`` (FRAME OWNER S2), never by this.
    public var elapsed: Double
    /// The display's refresh period; nil for a synthesized (stalled) frame.
    public var refreshInterval: Double?
    /// The time this frame shows: the display link's `targetTimestamp`; for a synthesized frame, when it was made.
    public var targetTimestamp: CFTimeInterval
    /// Seconds from the time the previous frame showed to the time this one shows, at most
    /// ``FrameScheduler/catchUpLimit``: after a late frame, motion stepped by it lands where its curve is at
    /// ``targetTimestamp``. The first frame from rest shows one refresh period (1/60 s for a synthesized one).
    public var frameElapsed: Double
}

/// A reason to receive frames: an animation, a drag autoscroll, a settle
/// wait. Active clients keep their scheduler's display link running; the
/// tick returns false to go idle, and the link stops with the last client.
@MainActor
public final class FrameClient {
    public let owner: String
    /// Visible motion (springs, autoscroll); false for batch work such as
    /// the daemon store drain, which the busy watchdog must not excuse.
    public let isAnimation: Bool
    /// Whether a synthesized frame from the scheduler's stall deadline may finish this client. Clients waiting for a
    /// display frame use `false` so recovery ticks do not stand in for a frame that was never shown.
    public let receivesStallTicks: Bool
    /// The client's priority class: ``MainWorkClass/frame`` (every frame, unbudgeted) unless the
    /// client was made with ``init(owner:budgeted:on:onFrame:)``.
    public let workClass: MainWorkClass
    private let onFrame: @MainActor (FrameTick) -> Bool
    /// Ends the client's work at its final state in one go (``FrameScheduler`` calls it for an
    /// animation in a window out of sight). Nil: the client is dropped with no more ticks.
    let settleNow: (@MainActor () -> Void)?
    /// Told when its window closed and the scheduler let the client go with no tick (``FrameScheduler/invalidate()``):
    /// a one-tick wait ends its work then instead of waiting for a frame that never comes.
    let droppedNow: (@MainActor () -> Void)?
    private let resolve: @MainActor () -> FrameScheduler
    private weak var scheduler: FrameScheduler?
    public private(set) var isActive = false

    /// `onFrame` returns true to keep ticking. The client ticks on the
    /// scheduler `resolve` returns when it activates.
    /// `settle` ends the work at its final state in one go when its window goes out of sight (nil:
    /// the client just stops; its owner activates it again when needed). `dropped` runs when its window closes while it
    /// is active.
    public init(owner: String, isAnimation: Bool = true, receivesStallTicks: Bool = true,
                scheduler resolve: @escaping @MainActor () -> FrameScheduler,
                settle: (@MainActor () -> Void)? = nil, dropped: (@MainActor () -> Void)? = nil,
                onFrame: @escaping @MainActor (FrameTick) -> Bool) {
        self.owner = owner
        self.isAnimation = isAnimation
        self.receivesStallTicks = receivesStallTicks
        self.settleNow = settle
        self.droppedNow = dropped
        self.workClass = .frame
        self.resolve = resolve
        self.onFrame = onFrame
    }

    /// A batch client of a budgeted class (``MainWorkClass/isBudgeted``) on the app's one
    /// ``MainWorkScheduler``: it ticks after the higher classes, only when ``MainFrameBudget/mayRun(_:)``
    /// lets its class run, and in turn with the other clients of its class; otherwise it stays
    /// active and ticks on the next frame. `onFrame` gets the budget: it runs its work through
    /// ``MainFrameBudget/run(_:owner:_:)``, one task at a time, and returns true to tick again while
    /// work is left. The client holds `work`: it never falls back to another scheduler.
    public init(owner: String, budgeted workClass: BudgetedWorkClass, on work: MainWorkScheduler,
                onFrame: @escaping @MainActor (FrameTick, MainFrameBudget) -> Bool) {
        self.owner = owner
        self.isAnimation = false
        self.receivesStallTicks = true
        self.settleNow = nil
        self.droppedNow = nil
        self.workClass = workClass.workClass
        let frames = work.frames, budget = work.budget
        self.resolve = { frames }
        self.onFrame = { tick in onFrame(tick, budget) }
    }

    /// A client of `view`'s window (``FrameScheduler/app`` while it has none).
    public convenience init(owner: String, view: NSView, onFrame: @escaping @MainActor (FrameTick) -> Bool) {
        self.init(owner: owner, scheduler: { [weak view] in view.map(FrameScheduler.forView) ?? .app }, onFrame: onFrame)
    }

    /// A client of a fixed scheduler (``FrameScheduler/app`` once that scheduler is gone,
    /// as for a view client without a window).
    public convenience init(owner: String, isAnimation: Bool = true, receivesStallTicks: Bool = true,
                            on scheduler: FrameScheduler,
                            onFrame: @escaping @MainActor (FrameTick) -> Bool) {
        self.init(owner: owner, isAnimation: isAnimation, receivesStallTicks: receivesStallTicks,
                  scheduler: { [weak scheduler] in scheduler ?? .app }, onFrame: onFrame)
    }

    /// Starts ticking (no effect while active).
    public func activate() {
        guard !isActive else { return }
        isActive = true
        let target = resolve()
        scheduler = target
        target.activate(self)
    }

    /// Stops ticking.
    public func deactivate() {
        guard isActive else { return }
        isActive = false
        scheduler?.deactivate(self)
        scheduler = nil
    }

    /// The scheduler went away: idle without calling back.
    func detach() {
        isActive = false
        scheduler = nil
    }

    /// Delivers a frame; false when the client went idle.
    func fire(_ tick: FrameTick) -> Bool {
        guard isActive else { return false }
        if onFrame(tick) && isActive { return true }
        isActive = false
        scheduler = nil
        return false
    }

    // No deinit. An active client is held by its scheduler, so a client is only released once it
    // is idle, and owners deactivate before they let go. An `isolated deinit` here hopped through
    // the Swift runtime on every release and trapped when a layout view left its window (cx-t7hu).
}
