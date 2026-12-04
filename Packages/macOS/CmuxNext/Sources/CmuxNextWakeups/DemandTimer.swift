import Foundation
import CmuxNextCompat

/// A one-shot deadline: debounce, timeout, delayed show/hide. The only timer
/// CmuxNext may use outside animation frames (plans/cmux-next/idle-wakeups.md).
///
/// It never repeats. ``schedule(after:_:)`` replaces a pending deadline
/// (reset); ``cancel()`` drops it. The clock is injected so tests do not
/// wait. Each fire records one wakeup in the ledger under `owner`.
///
/// A deadline that fired is no longer pending: the fire is claimed on the
/// timer's queue, then its action waits for its actor. A reset or cancel in
/// that gap does not stop the action, so an owner whose action must not run
/// after a reset checks its own generation in the action, on its actor
/// (`AgentPaneSpareRefiller`, `AgentPaneSpareWarm`).
///
/// A timer made with an `early` window may run up to that much before its
/// deadline on a wake that already happened (``WakeCoalescer``): the ledger
/// then records it as `coalesced`, not as a wakeup of its own. Each deadline
/// that fires is such a wake for the others.
///
/// On the system clock the deadline is a dispatch timer, which a cancel takes
/// back: a cancelled `Task.sleep` that has begun still wakes the process at its
/// old deadline, so each reset, cancel and ride cost the wakeup it saved (40
/// cancelled sleeps made 24 wakeups, 40 cancelled dispatch timers none). An
/// injected clock (tests) sleeps in a `Task`.
public final class DemandTimer: Sendable {
    public let owner: String
    private let clock: any Clock<Duration>
    private let ledger: WakeupLedger
    private let early: Duration
    private let coalescer: WakeCoalescer
    private let coalescerID: UInt64
    private let state = Mutex<State>(State())

    private enum Due {
        case continuous(ContinuousClock.Instant)
        case suspending(SuspendingClock.Instant)

        var remainingNanoseconds: UInt64 {
            let remaining: Duration = switch self {
            case .continuous(let target): ContinuousClock().now.duration(to: target)
            case .suspending(let target): SuspendingClock().now.duration(to: target)
            }
            return DemandTimer.nanoseconds(remaining)
        }
    }

    private struct Pending {
        let due: Due?
        let fire: @Sendable (DemandTimer) -> Void
    }

    private struct State {
        var generation: UInt64 = 0
        var task: Task<Void, Never>?
        /// Reused across resets: resumed once on creation with one permanent handler, parked via `.distantFuture`, cancelled only in `destroy()`.
        var source: DispatchSourceTimer?
        var pending: Pending?

        var isPending: Bool { task != nil || pending != nil }

        /// Disarms the pending sleep or parks the reusable dispatch timer without replacing its permanent handler.
        mutating func park(_ systemClock: SystemClock?) {
            task?.cancel()
            task = nil
            guard pending != nil else { return }
            pending = nil
            guard let source, let systemClock else { return }
            switch systemClock {
            case .continuous: source.schedule(wallDeadline: .distantFuture, leeway: .nanoseconds(0))
            case .suspending: source.schedule(deadline: .distantFuture, leeway: .nanoseconds(0))
            }
        }

        /// Drops the pending sleep and permanently cancels the dispatch timer (`deinit`).
        mutating func destroy() {
            task?.cancel()
            task = nil
            pending = nil
            source?.setEventHandler(handler: nil)
            source?.cancel()
            source = nil
        }
    }

    /// The system clock's kind, when `clock` is one (a dispatch timer then holds the deadline).
    private enum SystemClock { case continuous, suspending }
    private let systemClock: SystemClock?

    /// - Parameter early: How long before its deadline the timer may run on another wake (zero: never).
    public init(owner: String, clock: any Clock<Duration> = ContinuousClock(), ledger: WakeupLedger = .shared,
                early: Duration = .zero, coalescer: WakeCoalescer? = nil) {
        self.owner = owner
        self.clock = clock
        self.ledger = ledger
        self.early = early
        systemClock = clock is ContinuousClock ? .continuous : clock is SuspendingClock ? .suspending : nil
        let coalescer = coalescer ?? ledger.coalescer
        self.coalescer = coalescer
        coalescerID = coalescer.makeID()
    }

    deinit {
        state.withLock { $0.destroy() }
        coalescer.remove(coalescerID)
    }

    /// True while a deadline is pending.
    public var isScheduled: Bool { state.withLock { $0.isPending } }

    /// Runs `action` once after `delay`, replacing any pending deadline.
    public func schedule(after delay: Duration, _ action: @escaping @isolated(any) @Sendable () async -> Void) {
        schedule(after: delay, reason: "deadline", action)
    }

    /// ``schedule(after:_:)`` with the ledger's `reason` for its fire (what the deadline is for).
    public func schedule(after delay: Duration, reason: String,
                         _ action: @escaping @isolated(any) @Sendable () async -> Void) {
        let clock = clock
        let systemClock = systemClock
        let generation = state.withLock { state in
            state.task?.cancel()
            state.task = nil
            state.generation &+= 1
            let generation = state.generation
            if let systemClock {
                // Reuse the timer source across resets with one permanent handler so schedule and handler never race.
                let created = state.source == nil
                let source = state.source ?? DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                if created {
                    state.source = source
                    source.setEventHandler { [weak self] in self?.handleSourceEvent() }
                }
                let nanos = Int(clamping: Self.nanoseconds(delay))
                state.pending = Pending(
                    due: Self.due(for: systemClock, nanos: nanos),
                    fire: { $0.fired(reason: reason, action) }
                )
                Self.scheduleSource(source, clock: systemClock, nanos: nanos)
                if created { source.resume() }
            } else {
                state.task = Task { [weak self] in
                    do { try await clock.sleep(for: delay) } catch { return }
                    guard let self, self.take(generation) else { return }
                    self.recordFire(reason: reason)
                    await action()
                }
            }
            return generation
        }
        guard early > .zero, delay > early else {
            coalescer.remove(coalescerID)
            return
        }
        let opensAt = coalescer.nanoseconds &+ Self.nanoseconds(delay - early)
        coalescer.add(coalescerID, opensAt: opensAt) { [weak self] in
            guard let self, self.take(generation, cancelSleep: true) else { return }
            self.ledger.record(self.owner, reason: "coalesced")
            // task-owner: the action of a deadline that ran on another wake; ends when the action returns.
            Task(operation: action)
        }
    }

    /// The deadline fired (not a ride): it records its own wake, which the timers whose window is open share.
    private func recordFire(reason: String) {
        coalescer.remove(coalescerID)
        ledger.record(owner, reason: reason)
        coalescer.wake()
    }

    /// A dispatch timer's fire: records it, then starts the action.
    private func fired(reason: String, _ action: @escaping @isolated(any) @Sendable () async -> Void) {
        recordFire(reason: reason)
        // task-owner: the action of a deadline that fired; ends when the action returns.
        Task(operation: action)
    }

    private static func due(for systemClock: SystemClock, nanos: Int) -> Due? {
        guard nanos > 0 else { return nil }
        let delta = Duration.nanoseconds(nanos)
        return switch systemClock {
        case .continuous: .continuous(ContinuousClock().now.advanced(by: delta))
        case .suspending: .suspending(SuspendingClock().now.advanced(by: delta))
        }
    }

    private static func scheduleSource(_ source: DispatchSourceTimer, clock: SystemClock, nanos: Int) {
        let leeway = Self.leeway(nanos)
        switch clock {
        // Wall time goes on while the Mac sleeps, as ContinuousClock does; uptime does not.
        case .continuous: source.schedule(wallDeadline: .now() + .nanoseconds(nanos), leeway: leeway)
        case .suspending: source.schedule(deadline: .now() + .nanoseconds(nanos), leeway: leeway)
        }
    }

    /// Permanent dispatch source handler: re-arms when a stale or early wake arrives before `due`, else claims once.
    private func handleSourceEvent() {
        let systemClock = systemClock
        let fire = state.withLock { state -> (@Sendable (DemandTimer) -> Void)? in
            guard let systemClock, let pending = state.pending else { return nil }
            if let remaining = pending.due?.remainingNanoseconds, remaining > 0 {
                if let source = state.source {
                    Self.scheduleSource(source, clock: systemClock, nanos: Int(clamping: remaining))
                }
                return nil
            }
            state.park(systemClock)
            state.generation &+= 1
            return pending.fire
        }
        fire?(self)
    }

    /// A tenth of the delay, at most 100 ms, at least 1 ms: the kernel may join nearby deadlines into one wake.
    private static func leeway(_ nanos: Int) -> DispatchTimeInterval {
        .nanoseconds(min(max(nanos / 10, 1_000_000), 100_000_000))
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        guard duration > .zero else { return 0 }
        let (seconds, attoseconds) = duration.components
        let (scaled, overflow) = UInt64(clamping: seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return .max }
        let (total, addOverflow) = scaled.addingReportingOverflow(UInt64(clamping: attoseconds / 1_000_000_000))
        return addOverflow ? .max : total
    }

    /// Schedules only when nothing is pending (a deadline that is not pushed back).
    public func scheduleIfIdle(after delay: Duration, _ action: @escaping @isolated(any) @Sendable () async -> Void) {
        guard !isScheduled else { return }
        schedule(after: delay, action)
    }

    public func cancel() {
        let systemClock = systemClock
        state.withLock { state in
            state.park(systemClock)
            state.generation &+= 1
        }
        coalescer.remove(coalescerID)
    }

    /// Claims the fire for `generation`; false when it was reset or cancelled. `cancelSleep`: the fire runs on
    /// another wake, so its own sleep ends now.
    private func take(_ generation: UInt64, cancelSleep: Bool = false) -> Bool {
        let systemClock = systemClock
        return state.withLock { state in
            guard state.generation == generation, cancelSleep || !Task.isCancelled else { return false }
            if cancelSleep { state.task?.cancel() }
            state.task = nil
            // Park the dispatch timer: drop its pending closure and ensure a ride's deadline cannot wake later.
            if systemClock != nil { state.park(systemClock) }
            // Claimed once: the deadline's own fire and a ride on another wake race for the same schedule.
            state.generation &+= 1
            return true
        }
    }
}
