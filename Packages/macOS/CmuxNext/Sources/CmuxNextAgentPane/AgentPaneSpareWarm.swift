import AppKit
import CmuxNextWakeups

/// The New Tab spare pool's (CmuxNextApp's `NewTabSparePool`) own warm: one deadline, which each key, click or scroll
/// pushes back while input is watched, then the pool's warm. One arm runs at most one warm, and only the latest arm
/// runs one.
///
/// A fire belongs to the arm that set it. ``DemandTimer`` claims a fire on its own queue and then waits for the main
/// actor, so an arm in that gap replaced only the next deadline and the claimed fire ran as well. NewTabSparePressureTests'
/// first run (ultra2, 2026-12-02): the main thread was busy at launch past the launch warm's deadline, WebKit's answer
/// armed the warm again meanwhile, the claimed launch fire made the spare and the answer's warm ran after the kernel's
/// memory pressure event, reading the level with no Cmd-T asking for a page.
///
/// ```swift
/// warm.watchInput { [weak self] in self?.armWarm() }
/// warm.arm(after: idleInput) { [weak self] in self?.warmNow() }
/// ```
@MainActor
public final class AgentPaneSpareWarm {
    /// Maximum time continuous input events can defer warming an empty spare pool before the warm runs anyway.
    public static let defaultMaxDeferral: Duration = .milliseconds(1500)

    private let timer: DemandTimer
    private let now: @MainActor () -> Duration
    private var monitor: Any?
    /// The latest arm: a fire of an earlier one does nothing.
    private var generation = 0
    /// Hard deadline cap for the current bounded deferral stretch (nil when unbounded or idle).
    private var hardDeadline: Duration?
    /// Target deadline currently scheduled on `timer` (avoids redundant timer churn once capped).
    private var scheduledDeadline: Duration?

    public init(clock: any Clock<Duration> = ContinuousClock(),
                now: (@MainActor () -> Duration)? = nil) {
        self.timer = DemandTimer(owner: "NewTabSparePool.warm", clock: clock)
        if let now {
            self.now = now
        } else {
            let origin = ContinuousClock.now
            self.now = { origin.duration(to: ContinuousClock.now) }
        }
    }

    /// Whether the warm reads the memory pressure level now (``reading(_:)``): a normal it reads arms no warm more, since
    /// that warm goes on to make the spare itself. Since #72994 a reading hands normal to every subscriber, the pool's
    /// own included, whose arm was left once the warm filled the slot and read the level after the next pressure event.
    public private(set) var isReading = false

    /// Runs `read`, the warm's memory pressure question, with ``isReading`` set.
    public func reading<Answer>(_ read: () -> Answer) -> Answer {
        isReading = true
        defer { isReading = false }
        return read()
    }

    /// A deadline is set and its fire is not claimed yet (tests hold the main actor until the claim).
    var deadlinePending: Bool { timer.isScheduled }

    /// Runs `warm` once after `delay`, in place of any earlier arm, including one whose fire waits for the main actor.
    /// When `maxDeferral` is set, continuous input deferral (`fromInput: true`) cannot push the warm past
    /// `firstArmed + max(delay, maxDeferral)` so an active user never leaves an empty pool un-refilled indefinitely.
    public func arm(after delay: Duration, maxDeferral: Duration? = nil, fromInput: Bool = false,
                    _ warm: @escaping @MainActor @Sendable () -> Void) {
        let current = now()
        let effectiveDelay: Duration
        let target: Duration
        if let maxDeferral {
            let cap = hardDeadline ?? (current + max(delay, maxDeferral))
            let desired = min(current + delay, cap)
            if fromInput, let scheduledDeadline, desired <= scheduledDeadline {
                return
            }
            hardDeadline = cap
            target = desired
            effectiveDelay = desired > current ? (desired - current) : .zero
        } else {
            hardDeadline = nil
            target = current + delay
            effectiveDelay = delay
        }
        scheduledDeadline = target
        generation &+= 1
        let armed = generation
        timer.schedule(after: effectiveDelay) { @MainActor [weak self] in
            guard let self, generation == armed else { return }
            self.hardDeadline = nil
            self.scheduledDeadline = nil
            warm()
        }
    }

    /// Calls `input` at each key, click or scroll (the pool arms again: input pushes the warm back), until
    /// ``stopWatchingInput()``. A call while input is watched keeps the earlier `input`.
    public func watchInput(_ input: @escaping @MainActor @Sendable () -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { event in
            input()
            return event
        }
    }

    /// The warm ran: input pushes nothing back until the pool watches it again.
    public func stopWatchingInput() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Cancels any pending warm deadline and stops watching input (memory pressure, window close).
    public func cancel() {
        generation &+= 1
        hardDeadline = nil
        scheduledDeadline = nil
        timer.cancel()
        stopWatchingInput()
    }
}
