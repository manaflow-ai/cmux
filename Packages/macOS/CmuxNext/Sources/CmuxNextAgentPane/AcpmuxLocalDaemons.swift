import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import os

/// What this app knows of the acpmux daemons it starts on this Mac, kept for the whole launch. One
/// per app (`AppServices` makes it), handed to every ``AcpmuxHost`` and to Settings' daemon line
/// (``AcpmuxDaemonSummary/current(_:daemons:)``), so a handoff one host starts shows in that line
/// and a second Restart acpmux from another pane finds the first:
///
/// - the homes whose daemon a handoff or a takeover is stopping, until the lookup that starts the
///   bundled one settles (``mark(home:restarting:)``);
/// - the daemons (by pid) a person asked to replace with Restart acpmux, while that runs
///   (``AcpmuxSocketOwner/takeOver(environment:owner:daemons:)``): two clicks never stop two;
/// - the stops this launch made of each home's daemon by itself, and the daemons it started there,
///   to cap their rate (``claimAutomaticStop(home:pid:why:at:)``, ``launch(_:adoption:at:)``).
public nonisolated final class AcpmuxLocalDaemons: Sendable {
    /// Homes (standardized paths) whose daemon a handoff is stopping.
    private let restartingHomes = Mutex<Set<String>>([])
    /// Daemons (by pid) a Restart acpmux is stopping.
    private let stopping = Mutex<Set<Int32>>([])

    /// The app's one (`AppServices` makes it), or a test's own.
    public init() {}

    /// Notes that a handoff is stopping the daemon of `home`, or that it settled: its shutdown
    /// failed, the old daemon did not exit, or the lookup that starts the bundled one ended.
    func mark(home: URL, restarting: Bool) {
        let path = home.standardizedFileURL.path
        restartingHomes.withLock { homes in
            if restarting {
                _ = homes.insert(path)
            } else {
                _ = homes.remove(path)
            }
        }
    }

    /// Whether a handoff is stopping the daemon of `home` (``mark(home:restarting:)``).
    func isRestarting(home: URL) -> Bool {
        let path = home.standardizedFileURL.path
        return restartingHomes.withLock { $0.contains(path) }
    }

    /// Claims the stop of daemon `pid` for one Restart acpmux; false while another one stops it.
    func claimStop(_ pid: Int32) -> Bool {
        stopping.withLock { $0.insert(pid).inserted }
    }

    /// Ends the claim ``claimStop(_:)`` made.
    func endStop(_ pid: Int32) {
        _ = stopping.withLock { $0.remove(pid) }
    }

    /// Homes (standardized paths) whose daemon a person's restart stopped, and when.
    private let personStops = Mutex<[String: ContinuousClock.Instant]>([:])

    /// How long after a person's restart stopped the daemon a reconnect that finds none takes it
    /// as restarting: the start that follows (the page's next `ready` handshake, or the restart's
    /// own lookup) normally ends well inside it, and one that never came is said after it.
    static let personRestartWindow: Duration = .seconds(20)

    /// Notes that a person's Restart agent service, Restart acpmux or outdated-daemon restart is
    /// stopping the daemon of `home` (cmux#48605: other chats' reconnects stay quiet meanwhile
    /// instead of saying it stopped).
    func noteStoppedByPerson(home: URL, at now: ContinuousClock.Instant = .now) {
        let path = home.standardizedFileURL.path
        personStops.withLock { $0[path] = now }
    }

    /// The panes that listen for this app's acpmux answering (``answers()``), by listener.
    private let answerListeners = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    /// One event each time a lookup of this app's acpmux answers (``noteAnswered()``), newest only:
    /// a stopped pane asks again on it, never on a tick (hostRetry.ts `HOST_WAKE_EVENTS`).
    func answers() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        answerListeners.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in _ = self?.answerListeners.withLock { $0.removeValue(forKey: id) } }
        return stream
    }

    /// A lookup of this app's acpmux answered: tells every listener (``answers()``).
    func noteAnswered(socket: String? = nil) {
        // Only the daemon that answered can end its backoff. Another home may still be failing.
        if let socket, let gate = gates.withLock({ $0[socket] }) { gate.served() }
        for continuation in answerListeners.withLock({ Array($0.values) }) { continuation.yield() }
    }

    /// At most this many stops of one home's daemon that this launch makes by itself (a handoff for
    /// an update, a launch policy or the person key, a stray takeover) within ``automaticStopWindow``.
    /// Each is a restart: the app starts the next daemon. Two DEV launches of one bundle that handed
    /// each other's daemon off restarted it 267 times in 7 minutes (2026-12-01, try5): whatever a
    /// handoff's own guard misses, this bounds. A person's own restart never counts and is never refused.
    static let automaticStopLimit = 5
    static let automaticStopWindow: Duration = .seconds(600)

    /// When this launch stopped each home's daemon by itself (standardized paths), within the window.
    private let automaticStops = Mutex<[String: [ContinuousClock.Instant]]>([:])

    /// Claims one automatic stop of `home`'s daemon `pid` (`why`: for the log): false when this
    /// launch made ``automaticStopLimit`` of them within ``automaticStopWindow`` already, and the
    /// caller then keeps the daemon that runs. A claim counts whether or not the stop then happens.
    func claimAutomaticStop(home: URL, pid: Int32, why: String, at now: ContinuousClock.Instant = .now) -> Bool {
        let claimed = claimTime(in: automaticStops, home: home, limit: Self.automaticStopLimit, at: now)
        if !claimed {
            Self.logger.error("acpmux \(pid) \(why, privacy: .public), but this launch stopped the daemon of \(home.path, privacy: .public) \(Self.automaticStopLimit) times in the last \(String(describing: Self.automaticStopWindow), privacy: .public); it keeps running")
        }
        return claimed
    }

    /// At most this many daemons of one home this launch starts within ``automaticStopWindow``,
    /// whatever ended the ones before: a handoff, a crash, a daemon that exits as soon as it is up.
    /// A launch starts one in normal life; past the cap the lookup fails with the reason, and the
    /// pane asks again later (its own backoff) instead of starting one more each time.
    static let startLimit = 10

    /// When this launch started each home's daemon (standardized paths), within the window.
    private let starts = Mutex<[String: [ContinuousClock.Instant]]>([:])

    /// The person stop (by its time) whose one start outside ``startLimit`` a launch used, per home.
    private let personStartsTaken = Mutex<[String: ContinuousClock.Instant]>([:])

    /// Starts `environment`'s daemon (``AcpmuxDaemonLauncher/launchReporting(_:deadline:adoption:)``)
    /// within ``startLimit``: past it, throws ``AcpmuxDaemonLauncher/Failure/refused(_:)`` and starts
    /// nothing. A person's restart (``noteStoppedByPerson(home:at:)``) allows one start outside it. A
    /// launch that spawned nothing (it failed first, or another client's daemon won the lock) counts
    /// nothing; one whose daemon exited before it was ready counts, as a daemon that keeps crashing does.
    func launch(_ environment: AcpmuxEnvironment, adoption: AcpmuxAdoptionGate,
                at now: ContinuousClock.Instant = .now) async throws -> AcpmuxDaemonLauncher.Launched {
        // One launch per socket at a time, a backoff after a failure, and an untrusted executable
        // never tried again until its file changes (``LaunchGate``, RFD 0112): panes that ask again
        // on every event never make a burst of launches or of signature checks.
        do {
            return try await gate(socket: environment.socketPath).run(
                executable: environment.executable, waits: false, classify: Self.launchFailure
            ) {
                try await launchCounted(environment, adoption: adoption, at: now)
            }
        } catch let blocked as LaunchGate.Blocked {
            // The same refusal as the launch that checked the file; the pane says it as before.
            throw AcpmuxDaemonLauncher.Failure.untrustedExecutable(blocked.executable)
        } catch is LaunchGate.Held {
            // Inside the backoff: the pane stays quiet and asks again (its own backoff), as while a daemon restarts.
            throw AgentPaneHostError.daemonRestarting
        }
    }

    /// The launch gate of each socket path (``launch(_:adoption:at:)``).
    private let gates = Mutex<[String: LaunchGate]>([:])

    /// The launch gate of the daemon on `socket`.
    func gate(socket: String) -> LaunchGate {
        gates.withLock { gates in
            if let gate = gates[socket] { return gate }
            let gate = LaunchGate()
            gates[socket] = gate
            return gate
        }
    }

    /// The gate's class of a launch failure; nil for one that says nothing about the daemon.
    @Sendable private static func launchFailure(_ error: any Error) -> LaunchGate.Failure? {
        switch error {
        case let failure as AcpmuxDaemonLauncher.Failure:
            switch failure {
            case .untrustedExecutable: LaunchGate.classify(acpmux: "untrustedExecutable")
            case .exited: LaunchGate.classify(acpmux: "exited")
            case .noWebSocket: LaunchGate.classify(acpmux: "noWebSocket")
            case .spawnFailed: LaunchGate.classify(acpmux: "spawnFailed")
            case .refused: LaunchGate.classify(acpmux: "refused")
            }
        case is AgentPaneDeadlineExceeded: LaunchGate.classify(acpmux: "timedOut")
        case is CancellationError: nil
        default: LaunchGate.classify(acpmux: "other")
        }
    }

    /// ``launch(_:adoption:at:)`` once the gate let it through: the start cap, then the launch.
    private func launchCounted(_ environment: AcpmuxEnvironment, adoption: AcpmuxAdoptionGate,
                               at now: ContinuousClock.Instant) async throws -> AcpmuxDaemonLauncher.Launched {
        let home = environment.home
        let byPerson = takePersonStart(home: home, at: now)
        guard byPerson || claimTime(in: starts, home: home, limit: Self.startLimit, at: now) else {
            Self.logger.error("acpmux of \(home.path, privacy: .public) not started: this launch started it \(Self.startLimit) times in 10 minutes")
            // The person's way out: a new launch of the app starts with no starts counted.
            throw AcpmuxDaemonLauncher.Failure.refused(String(
                localized: "agentPane.error.cause.startLimit",
                defaultValue: "it stopped too often. To start it now, quit and reopen cmux",
                bundle: .localizedModule))
        }
        do {
            let launched = try await AcpmuxDaemonLauncher.launchReporting(environment, adoption: adoption)
            if !launched.startedHere, !byPerson { releaseTime(in: starts, home: home, at: now) }
            return launched
        } catch {
            switch error as? AcpmuxDaemonLauncher.Failure {
            case .spawnFailed?, .untrustedExecutable?:
                if !byPerson { releaseTime(in: starts, home: home, at: now) }
            default:
                break
            }
            throw error
        }
    }

    /// Takes the one start a person's restart of `home` allows outside ``startLimit``: true once per
    /// restart, within ``personRestartWindow`` of it.
    private func takePersonStart(home: URL, at now: ContinuousClock.Instant) -> Bool {
        let path = home.standardizedFileURL.path
        guard let stoppedAt = personStops.withLock({ $0[path] }), now - stoppedAt < Self.personRestartWindow else {
            return false
        }
        return personStartsTaken.withLock { taken in
            guard taken[path] != stoppedAt else { return false }
            taken[path] = stoppedAt
            return true
        }
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.acpmux")

    /// Whether a person's restart stopped the daemon of `home` within ``personRestartWindow``.
    func stoppedByPerson(home: URL, at now: ContinuousClock.Instant = .now) -> Bool {
        let path = home.standardizedFileURL.path
        return personStops.withLock { stops in
            guard let at = stops[path] else { return false }
            if now - at < Self.personRestartWindow { return true }
            stops[path] = nil
            return false
        }
    }
}

/// Adds `now` to `home`'s times in `table` unless `limit` of them fall within
/// ``AcpmuxLocalDaemons/automaticStopWindow`` (``AcpmuxLocalDaemons/claimAutomaticStop(home:pid:why:at:)``,
/// ``AcpmuxLocalDaemons/launch(_:adoption:at:)``).
nonisolated private func claimTime(in table: borrowing Mutex<[String: [ContinuousClock.Instant]]>, home: URL, limit: Int,
                                   at now: ContinuousClock.Instant) -> Bool {
    let path = home.standardizedFileURL.path
    return table.withLock { times in
        var recent = (times[path] ?? []).filter { now - $0 < AcpmuxLocalDaemons.automaticStopWindow }
        defer { times[path] = recent.isEmpty ? nil : recent }
        guard recent.count < limit else { return false }
        recent.append(now)
        return true
    }
}

/// Takes back one `now` that ``claimTime(in:home:limit:at:)`` added for `home`: that claim started nothing.
nonisolated private func releaseTime(in table: borrowing Mutex<[String: [ContinuousClock.Instant]]>, home: URL,
                                     at now: ContinuousClock.Instant) {
    let path = home.standardizedFileURL.path
    table.withLock { times in
        guard var recent = times[path], let index = recent.lastIndex(of: now) else { return }
        recent.remove(at: index)
        times[path] = recent.isEmpty ? nil : recent
    }
}
