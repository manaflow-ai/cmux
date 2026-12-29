public import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextWakeups
import Foundation
public import Observation
import os

/// The local daemon's recovery while it cannot be reached (cx-jniyz.1): the
/// launch window offers Retry Now and, once a plain `server ensure` failed or the
/// connected daemon stopped answering (``offersRestart``), Restart cmux-tui, with
/// why the start failed (``startFailure``: a full disk is told apart, restore fuzz
/// h2). A window that shows content offers it in a notice (`DaemonRecoveryNotice`).
/// Remote machines have no launcher, so they offer neither. An owner whose ensures
/// keep failing as a stuck owner makes them fail for a sustained window restarts
/// without the button (``UnresponsiveOwnerWatch``, once per owner process) unless
/// ``restartsUnresponsiveOwner`` says no.
@MainActor
@Observable
public final class DaemonRecovery {
    /// Highest-precedence daemon recovery phase for AX and `debug.daemon` observability.
    public nonisolated enum Phase: Equatable, Sendable, CustomStringConvertible {
        case healthy
        case restoring(RestoreProgressReport)
        case startFailing(DaemonStartFailure, persistent: Bool)
        case unresponsive
        case restarting
        case restartFailed(reason: String, requested: Bool)

        public var phaseLabel: String {
            switch self {
            case .healthy: "healthy"
            case .restoring: "restoring"
            case .startFailing(_, persistent: false): "startFailing.transient"
            case .startFailing(_, persistent: true): "startFailing.persistent"
            case .unresponsive: "unresponsive"
            case .restarting: "restarting"
            case .restartFailed(_, requested: false): "restartFailed.automatic"
            case .restartFailed(_, requested: true): "restartFailed.requested"
            }
        }
        public var description: String { phaseLabel }
    }

    /// Composed recovery sub-states: preserves orthogonal failure context across restarts and restores
    /// while eliminating invalid paired flag states (`startFailurePersists && startFailure == nil`,
    /// `isRestoring != (restoring != nil)`, `requestedRestartFailed && restartFailure == nil`,
    /// `isRestarting && restartFailure != nil`).
    private nonisolated struct State: Equatable, Sendable {
        enum Start: Equatable, Sendable { case ok, failing(DaemonStartFailure, persistent: Bool) }
        enum Heartbeat: Equatable, Sendable { case answering, unresponsive }
        enum Restore: Equatable, Sendable { case idle, restoring(RestoreProgressReport) }
        enum Restart: Equatable, Sendable { case idle, restarting, failed(reason: String, requested: Bool) }

        var hasLauncher = false
        var start: Start = .ok
        var heartbeat: Heartbeat = .answering
        var restore: Restore = .idle
        var restart: Restart = .idle

        var offersRestart: Bool { hasLauncher && (start != .ok || heartbeat == .unresponsive) }
        var startFailure: DaemonStartFailure? { if case .failing(let failure, _) = start { failure } else { nil } }
        var startFailurePersists: Bool { if case .failing(_, persistent: true) = start { true } else { false } }
        var daemonNotAnswering: Bool { heartbeat == .unresponsive }
        var restoring: RestoreProgressReport? { if case .restoring(let report) = restore { report } else { nil } }
        var isRestoring: Bool { restore != .idle }
        var isRestarting: Bool { restart == .restarting }
        var restartFailure: String? { if case .failed(let reason, _) = restart { reason } else { nil } }
        var requestedRestartFailed: Bool { if case .failed(_, requested: true) = restart { true } else { false } }

        var phase: Phase {
            switch restart {
            case .restarting: return .restarting
            case .failed(let reason, let requested): return .restartFailed(reason: reason, requested: requested)
            case .idle: break
            }
            if case .restoring(let report) = restore { return .restoring(report) }
            if case .failing(let failure, let persistent) = start { return .startFailing(failure, persistent: persistent) }
            if heartbeat == .unresponsive { return .unresponsive }
            return .healthy
        }
    }

    @ObservationIgnored private var state = State()

    /// Current highest-precedence recovery phase (observable).
    public var phase: Phase { access(keyPath: \.phase); return state.phase }
    /// The last `server ensure` failed (``startFailure``) or the connected daemon stopped answering (``daemonNotAnswering``).
    public var offersRestart: Bool { access(keyPath: \.offersRestart); return state.offersRestart }
    /// Why the last `server ensure` failed; nil after one that worked.
    public var startFailure: DaemonStartFailure? { access(keyPath: \.startFailure); return state.startFailure }
    /// The start keeps failing (``NoticePolicy``): cmux-tui is down until the person acts.
    public var startFailurePersists: Bool { access(keyPath: \.startFailurePersists); return state.startFailurePersists }
    /// When the failed starts of ``startFailurePersists`` began; nil after a start that worked.
    @ObservationIgnored private var failingSince: ContinuousClock.Instant?
    /// When failed starts count as cmux-tui being down (tests shorten it).
    @ObservationIgnored var noticePolicy = NoticePolicy.standard
    /// Now, for ``noticePolicy``'s window (tests move it).
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// The connected daemon leaves its heartbeat unanswered while its process is alive.
    public var daemonNotAnswering: Bool { access(keyPath: \.daemonNotAnswering); return state.daemonNotAnswering }
    /// The `server ensure` a not-answering daemon's heartbeat started (``noteDaemonAnswering(_:)``); nil when none runs.
    @ObservationIgnored private var ownerProbe: Task<Void, Never>?
    /// The session owner is restoring while the app waits for it (``EnsureOutcome/restoring``). Nil once an ensure ends.
    public var restoring: RestoreProgressReport? { access(keyPath: \.restoring); return state.restoring }
    /// ``restoring`` is set: changes only when a restore starts or ends, not at each progress line, so the sidebar's rows
    /// and the startup deadline follow it without a redraw per line.
    public var isRestoring: Bool { access(keyPath: \.isRestoring); return state.isRestoring }
    /// ``restoring`` in the person's words ("Restoring sessions… 4m 12s"); nil while none.
    public var restoringText: String? { restoring.map { RefusalStrings.restoringSessions(waitedMs: $0.waitedMs) } }
    /// ``restoringText`` for the sidebar's card, once the restore has waited the shared bound
    /// (``QuietHold/connectionDelay``); nil before.
    public var restoringCardText: String? {
        guard let restoring, restoring.waitedMs >= UInt64(QuietHold.connectionDelaySeconds * 1000) else { return nil }
        return RefusalStrings.restoringSessions(waitedMs: restoring.waitedMs)
    }
    /// When the restore ``restoring`` reports began, and its owner; nil after a start that worked.
    @ObservationIgnored private var restoreBegan: (pid: Int32?, at: Date)?
    /// A Restart runs (up to 20 s of probe and stop, then the new owner's start).
    public var isRestarting: Bool { access(keyPath: \.isRestarting); return state.isRestarting }
    /// Why the last Restart did not work (for Copy Details); nil after Retry Now or a Restart that worked.
    public var restartFailure: String? { access(keyPath: \.restartFailure); return state.restartFailure }
    /// ``restartFailure`` is of a Restart the person asked for (not the automatic one): it shows the notice at once.
    public var requestedRestartFailed: Bool { access(keyPath: \.requestedRestartFailed); return state.requestedRestartFailed }

    private func updateState(_ mutate: (inout State) -> Void) {
        let old = state
        var next = old
        mutate(&next)
        guard next != old else { return }
        state = next
        if old.phase != next.phase { withMutation(keyPath: \.phase) {} }
        if old.offersRestart != next.offersRestart { withMutation(keyPath: \.offersRestart) {} }
        if old.startFailure != next.startFailure { withMutation(keyPath: \.startFailure) {} }
        if old.startFailurePersists != next.startFailurePersists { withMutation(keyPath: \.startFailurePersists) {} }
        if old.daemonNotAnswering != next.daemonNotAnswering { withMutation(keyPath: \.daemonNotAnswering) {} }
        if old.restoring != next.restoring { withMutation(keyPath: \.restoring) {} }
        if old.isRestoring != next.isRestoring { withMutation(keyPath: \.isRestoring) {} }
        if old.isRestarting != next.isRestarting { withMutation(keyPath: \.isRestarting) {} }
        if old.restartFailure != next.restartFailure { withMutation(keyPath: \.restartFailure) {} }
        if old.requestedRestartFailed != next.requestedRestartFailed { withMutation(keyPath: \.requestedRestartFailed) {} }
    }
    /// When an unresponsive owner restarts by itself (tests shorten it before `attach`).
    @ObservationIgnored var unresponsivePolicy = UnresponsiveOwnerWatch.Policy.standard
    private nonisolated let restartsUnresponsive = Mutex<@Sendable () -> Bool>({ true })
    @ObservationIgnored private var launcher: DaemonLauncher?
    @ObservationIgnored private var watch: UnresponsiveOwnerWatch?
    @ObservationIgnored private var wake: RetryWake?
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.daemon")
    /// App health holds replacements (``AppHealth/holdsReplace``: the owner is restoring and still
    /// makes progress): the watch's automatic restart waits; a person's Restart still runs.
    @ObservationIgnored public var holdsReplace: @Sendable () -> Bool = { false }

    /// When failed starts count as cmux-tui being down (``startFailurePersists``): a full disk at once, because only
    /// the person can free space; any other failure once at least ``failedStarts`` starts in a row failed over at
    /// least ``sustained``. The reconnect tries at least every 30 s (`RetryPolicy.localReconnect`), so a start that
    /// stays broken is told within about ``sustained`` plus one attempt.
    public struct NoticePolicy: Sendable, Equatable {
        public var failedStarts: Int
        public var sustained: Duration

        /// Three failed starts over two minutes: past a restart under heavy load (each failed ensure already
        /// waited 20 s of silence, or the owner's restore bound).
        public static let standard = NoticePolicy(failedStarts: 3, sustained: .seconds(120))

        public init(failedStarts: Int, sustained: Duration) {
            self.failedStarts = failedStarts
            self.sustained = sustained
        }
    }

    public init() {}

    /// True once the local daemon's launcher is known (`DaemonService.start(launch:)`).
    public var canRetry: Bool { wake != nil }

    /// Whether an owner that stays unresponsive restarts without asking (default on). Read before
    /// each automatic restart, off the main actor; the App sets it to its Debug Settings toggle.
    public nonisolated var restartsUnresponsiveOwner: @Sendable () -> Bool {
        get { restartsUnresponsive.load() }
        set { restartsUnresponsive.store(newValue) }
    }

    /// Follows `launcher`'s ensure outcomes; `wake` is the service's retry wake.
    func attach(_ launcher: DaemonLauncher, wake: RetryWake) {
        self.launcher = launcher
        self.wake = wake
        updateState { $0.hasLauncher = true }
        // The button's restart: the terminal hosts are separate processes,
        // so they outlive the stuck owner and the next owner adopts them.
        watch?.stop()
        let watch = UnresponsiveOwnerWatch(policy: unresponsivePolicy, isEnabled: { [weak self] in
            self?.restartsUnresponsiveOwner() ?? false
        }, replace: { [weak self] claim in
            await self?.restartUnresponsive(claim) ?? false
        })
        self.watch = watch
        launcher.ensureOutcome.follow(watch)
        let outcome = launcher.ensureOutcome
        outcome.observe { [weak self] in
            guard let self else { return }
            noteStart(outcome.failure, failedInARow: outcome.failedInARow)
        }
        noteStart(outcome.failure, failedInARow: outcome.failedInARow)
        outcome.observeRestoring { [weak self] in self?.noteRestoring(outcome.restoring) }
        noteRestoring(outcome.restoring)
    }

    /// The running ensure's restore progress changed (nil: it ended).
    func noteRestoring(_ report: RestoreProgressReport?) {
        guard var report else {
            updateState { $0.restore = .idle }
            return
        }
        let began = report.updatedAt.addingTimeInterval(-Double(report.waitedMs) / 1000)
        if let earlier = restoreBegan, earlier.pid == report.pid {
            restoreBegan = (report.pid, min(earlier.at, began))
        } else {
            restoreBegan = (report.pid, began)
            let pid = report.pid.map { String($0) } ?? "unknown"
            logger.notice("cmux-tui is restoring sessions (pid \(pid, privacy: .public)); the app waits for it")
        }
        report.waitedMs = UInt64(max(0, report.updatedAt.timeIntervalSince(restoreBegan?.at ?? began)) * 1000)
        updateState { $0.restore = .restoring(report) }
    }

    /// The connected daemon answers its heartbeat (true) or left one more ask unanswered while its connection stays
    /// open (false; ``DaemonConnection/observeAnswering(_:)``). While it does not answer, each unanswered ask runs one
    /// plain `server ensure` when none runs, so ``UnresponsiveOwnerWatch`` judges the owner exactly as it did when a
    /// missed heartbeat closed the connection and the reconnect ran the ensure: a stuck owner is still restarted (when
    /// ``restartsUnresponsiveOwner`` allows it) and Restart is offered, while the connection and its requests wait.
    func noteDaemonAnswering(_ answering: Bool, connection: DaemonConnection? = nil) {
        let next: State.Heartbeat = answering ? .answering : .unresponsive
        if state.heartbeat != next {
            logger.notice("cmux-tui \(answering ? "answers again" : "is not answering; its connection stays open", privacy: .public)")
            updateState { $0.heartbeat = next }
        }
        if answering {
            ownerProbe?.cancel()
            ownerProbe = nil
        } else if let connection {
            probeOwner(connection)
        }
    }

    /// One `server ensure` for the watch, unless one runs already.
    private func probeOwner(_ connection: DaemonConnection) {
        guard ownerProbe == nil, let launcher else { return }
        // task-owner: one ensure at a time (`ownerProbe`), bounded by the ensure's own deadlines; an answer or
        // `detach` cancels it. Off main: it awaits the ensure process; its one step on main clears `ownerProbe`.
        ownerProbe = Task { @concurrent [weak self] in
            await connection.reconnectIfSilent { await launcher.probeOwner() }
            await self?.ownerProbeEnded()
        }
    }

    private func ownerProbeEnded() {
        if !Task.isCancelled { ownerProbe = nil }
    }

    /// The launcher's last ensure ended: `failure` nil when it worked; `failedInARow` ensures failed since one worked.
    func noteStart(_ failure: DaemonStartFailure?, failedInARow: Int) {
        if failure == nil {
            failingSince = nil
            restoreBegan = nil
        } else if failingSince == nil {
            failingSince = now()
        }
        let persists = failure.map { failure in
            failure.isDiskFull || (failedInARow >= noticePolicy.failedStarts
                && failingSince.map { now() - $0 >= noticePolicy.sustained } == true)
        } ?? false
        if let failure {
            // Notice level, so it outlives the in-memory `.info` lines of the connection's reconnect (`log show` finds it).
            logger.notice("cmux-tui start failed (\(failedInARow, privacy: .public) in a row, \(persists ? "down" : "retrying quietly", privacy: .public)): \(failure.detail, privacy: .public)")
        }
        updateState {
            if let failure {
                $0.start = .failing(failure, persistent: persists)
            } else {
                $0.start = .ok
                // An ensure that worked (the owner recovered by itself) ends an earlier Restart's failure.
                if case .failed = $0.restart { $0.restart = .idle }
            }
        }
    }

    /// Ends the automatic restart: the service shut its connection down (`shutdownConnection`), so
    /// nothing may start an owner again behind it. A later `attach` follows the launcher afresh.
    func detach() {
        watch?.stop()
        watch = nil
        ownerProbe?.cancel()
        ownerProbe = nil
    }

    /// The watch's restart: on the main actor, only while no Restart runs and the watch still
    /// claims it (the toggle on, the same owner still stuck), then the button's restart.
    /// No suspension between the claim and `restart` setting ``isRestarting``.
    private func restartUnresponsive(_ claim: @Sendable () -> Bool) async -> Bool {
        guard launcher != nil, !isRestarting else { return false }
        // Before the claim, which spends the watch's allowance for this owner.
        if holdsReplace() {
            logger.notice("cmux-tui automatic restart held: the owner is restoring and still makes progress")
            return false
        }
        guard claim() else { return false }
        return await restart(automatic: true)
    }

    /// Tries to connect now instead of at the next backoff step.
    public func retryNow() {
        updateState { if case .failed = $0.restart { $0.restart = .idle } }
        wake?.fire()
    }

    /// Stops the unresponsive owner and starts a new one (`server ensure
    /// --replace-unresponsive`), then tries to connect at once. SIGTERM
    /// leaves the terminal hosts running and the new owner adopts them.
    /// `automatic`: the watch asked, not the button (for the log). True when it replaced.
    @discardableResult
    public func restart(automatic: Bool = false) async -> Bool {
        guard let launcher, !isRestarting else { return false }
        updateState { $0.restart = .restarting }
        let source = automatic ? "automatic" : "requested"
        var replaced = false
        do {
            // The automatic restart asks app health again just before the replace starts; a person's Restart runs regardless.
            let result = try await launcher.replaceUnresponsive(unlessHeld: automatic ? holdsReplace : nil)
            replaced = true
            logger.notice("cmux-tui restart (\(source, privacy: .public)): \(result.status, privacy: .public), pid \(result.pid)")
            updateState { $0.restart = .idle }
        } catch let refusal as DaemonLauncher.ReplaceRefusal where refusal.code == DaemonLauncher.ReplaceRefusal.heldCode {
            logger.notice("cmux-tui automatic restart held at its start: the owner is restoring and still makes progress")
            updateState { $0.restart = .idle }
        } catch {
            let reason = String(describing: error)
            updateState { $0.restart = .failed(reason: reason, requested: !automatic) }
            logger.error("cmux-tui restart (\(source, privacy: .public)) failed: \(reason, privacy: .public)")
        }
        wake?.fire()
        return replaced
    }
}
