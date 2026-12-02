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
    private let timer: DemandTimer
    private var monitor: Any?
    /// The latest arm: a fire of an earlier one does nothing.
    private var generation = 0

    /// `owner`: the wakeup ledger's name for the deadline's fires.
    public init(owner: String = "NewTabSparePool.warm") {
        timer = DemandTimer(owner: owner)
    }

    /// A deadline is set and its fire is not claimed yet (tests hold the main actor until the claim).
    var deadlinePending: Bool { timer.isScheduled }

    /// Runs `warm` once after `delay`, in place of any earlier arm, including one whose fire waits for the main actor.
    public func arm(after delay: Duration, _ warm: @escaping @MainActor @Sendable () -> Void) {
        generation &+= 1
        let armed = generation
        timer.schedule(after: delay) { @MainActor [weak self] in
            guard let self, generation == armed else { return }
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
}
