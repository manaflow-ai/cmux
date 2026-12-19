import CmuxNextCompat
import Foundation

/// What the local daemon's launcher and connection tell app health (the shared health contract,
/// parts `sessionDaemon`, `acpmux` and `pageHost`): read-only facts, never a decision. The kill,
/// replace, timeout and reconnect rules stay their owners'. One instance per service, injected: the
/// launcher (``DaemonLauncher/health``) and the connection (``DaemonConnectionConfiguration/health``)
/// write to it, and the App binds its receiver once (``bind(_:)``). A sink made before the App's
/// services exist (the launch's first connect attempt) keeps its first signals until it is bound.
public final class DaemonHealthSink: Sendable {
    public enum Signal: Sendable, Equatable {
        /// The owner an ensure waits on reported its first restore progress: a start that counts
        /// toward a restart loop. A probe of an owner that is up but not answering never sends it.
        case started
        /// An owner answers (`server status` found it, or `server ensure` returned it).
        case ready(pid: Int32)
        /// `server ensure` failed or timed out: the owner it started did not become ready.
        case exited
        /// The owner `server ensure` waits on reported restore progress (a `--restore-progress` write).
        case restoring
        /// A request ended in `DaemonError.timedOut` at the control deadline (the first since the last
        /// answer; ``DaemonHealthSink/judgesDaemon(timeout:control:)``), and no other request was
        /// answered for ``answerSilence``: one slow request beside answered ones is no lost connection.
        case requestTimedOut
        /// A request was answered after a timeout.
        case requestAnswered
        /// The daemon's page listener had to be asked for (its credential file was missing).
        case pageListenerMissing
        /// The daemon's page listener is up.
        case pageListenerReady
    }

    private struct State {
        var receiver: (@Sendable (Signal) -> Void)?
        /// Signals before the first ``bind(_:)`` (at most ``earlyLimit`` before it starts), and those
        /// that arrive while it delivers them, so a newer signal never passes an older one.
        var early: [Signal] = []
        var binding = false
        var timedOut = false
        /// When a request was last answered (``now``), nil before the first answer.
        var answeredAt: Double?
    }

    static let earlyLimit = 16
    private let state = Mutex(State())
    private let now: @Sendable () -> Double

    /// How long the daemon may answer nothing before a timed-out request reads as a lost connection,
    /// and before app health may drop the socket (``answered(within:)``): the request deadline
    /// (`DaemonConnection.defaultRequestTimeout`, 30 s) and the heartbeat's window. On Nightly at load
    /// ~120 (cmux#73990, 2026-12-03) one request timed out while the daemon answered hundreds of others
    /// (`put-session` p90 26.7 s, `identify` p90 15 s, `handoff_wait` long polls p50 25 s): the first
    /// timeout said "disconnected", the repair ladder's second step dropped the socket 5 times in 3.5 h,
    /// and every request in flight, a Cloud start's among them, failed "closed by client".
    public static let answerSilence: Double = 30

    public convenience init() { self.init(now: { ProcessInfo.processInfo.systemUptime }) }

    /// `now`: the clock answers are timed on, in seconds (the system uptime; tests set it).
    init(now: @escaping @Sendable () -> Double) {
        self.now = now
    }

    /// Whether the daemon answered a request within the last `seconds`.
    public func answered(within seconds: Double = DaemonHealthSink.answerSilence) -> Bool {
        let at = state.withLock { $0.answeredAt }
        return at.map { now() - $0 <= seconds } ?? false
    }

    /// Sends every signal to `receiver` from now on, on the thread that saw it; the signals that came
    /// before go first.
    public func bind(_ receiver: @escaping @Sendable (Signal) -> Void) {
        state.withLock { $0.binding = true }
        // Drains until nothing waits, then takes over: a signal noted meanwhile queues behind the
        // ones being delivered. At most `earlyLimit` passes; past them the receiver takes over and the
        // rest goes once (a signal noted during that last batch may then pass it).
        for _ in 0..<Self.earlyLimit {
            let batch = state.withLock { state -> [Signal] in
                guard !state.early.isEmpty else {
                    (state.receiver, state.binding) = (receiver, false)
                    return []
                }
                defer { state.early = [] }
                return state.early
            }
            guard !batch.isEmpty else { return }
            for signal in batch { receiver(signal) }
        }
        let rest = state.withLock { state -> [Signal] in
            (state.receiver, state.binding) = (receiver, false)
            defer { state.early = [] }
            return state.early
        }
        for signal in rest { receiver(signal) }
    }

    /// Hands every signal on to `sink` (a launch's first attempt to the service that takes it over).
    public func forward(to sink: DaemonHealthSink) {
        bind { sink.note($0) }
    }

    public func note(_ signal: Signal) {
        let receiver = state.withLock { state -> (@Sendable (Signal) -> Void)? in
            if state.receiver == nil, state.binding || state.early.count < Self.earlyLimit { state.early.append(signal) }
            return state.receiver
        }
        receiver?(signal)
    }

    /// One request's end: only a change (the first timeout, the first answer after it) is a signal.
    /// A timeout while another request was answered within ``answerSilence`` is none: the daemon is
    /// busy, not gone, and the next timeout after that silence still says so.
    func noteRequest(timedOut: Bool) {
        let at = now()
        let changed = state.withLock { state -> Bool in
            if !timedOut { state.answeredAt = at }
            if timedOut, let answered = state.answeredAt, at - answered <= Self.answerSilence { return false }
            guard state.timedOut != timedOut else { return false }
            state.timedOut = timedOut
            return true
        }
        if changed { note(timedOut ? .requestTimedOut : .requestAnswered) }
    }

    /// Whether a request that timed out after `timeout` says the daemon does not answer (``Signal/requestTimedOut``,
    /// whose repair drops the connection): only at the control deadline `control` (the heartbeat's window; nil:
    /// ``DaemonConnection/defaultRequestTimeout``) or past it. A caller's shorter deadline is its own budget: under
    /// load the resource sampler's 1 s `terminal-resources` passed while the daemon answered, and app health dropped
    /// the live connection 2 s later, failing every request in flight
    /// (https://github.com/manaflow-ai/cmux/issues/74175).
    static func judgesDaemon(timeout: Duration?, control: Duration?) -> Bool {
        guard let timeout else { return false }
        return timeout >= (control ?? DaemonConnection.defaultRequestTimeout)
    }

    /// A request timed out after `timeout`: a signal only when that says the daemon does not answer
    /// (``judgesDaemon(timeout:control:)``).
    func noteTimeout(after timeout: Duration?, control: Duration?) {
        if Self.judgesDaemon(timeout: timeout, control: control) { noteRequest(timedOut: true) }
    }
}

/// One ensure's progress for app health: its first progress write is the start (``DaemonHealthSink/Signal/started``),
/// then each write is ``DaemonHealthSink/Signal/restoring``, until ``end(_:)`` sends the ensure's outcome.
///
/// The writes arrive on the stdout watch's own queue, so the ensure's last one (its JSON result) can be
/// seen after the ensure returned. A write after the end is dropped: noted late, it read as a restore
/// that never progressed, and app health showed "Session service isn't responding" (2026-11-13).
final class EnsureProgressNote: Sendable {
    private enum Phase { case waiting, started, ended }

    private let sink: DaemonHealthSink
    // Lock carve-out: the stdout watch's synchronous DispatchSource handler and the ensure's end race
    // on this phase; the note is sent under it so no progress lands after the outcome.
    private let phase = Mutex(Phase.waiting)

    init(_ sink: DaemonHealthSink) { self.sink = sink }

    func progressed() {
        phase.withLock { phase in
            switch phase {
            case .ended: return
            case .waiting:
                phase = .started
                sink.note(.started)
            case .started: break
            }
            sink.note(.restoring)
        }
    }

    /// The ensure ended: `outcome` is ``DaemonHealthSink/Signal/ready(pid:)``, ``DaemonHealthSink/Signal/exited``,
    /// or nil for a refused replace (which stopped nothing). Later writes are dropped.
    func end(_ outcome: DaemonHealthSink.Signal?) {
        phase.withLock { phase in
            phase = .ended
            if let outcome { sink.note(outcome) }
        }
    }
}
