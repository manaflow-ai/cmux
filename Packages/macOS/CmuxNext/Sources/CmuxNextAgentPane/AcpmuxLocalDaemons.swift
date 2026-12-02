import CmuxNextCompat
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
/// - the stops this launch made of each home's daemon by itself, to cap their rate
///   (``claimAutomaticStop(home:pid:why:at:)``).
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
    func noteAnswered() {
        for continuation in answerListeners.withLock({ Array($0.values) }) { continuation.yield() }
    }

    /// At most this many stops of one home's daemon that this launch makes by itself (a handoff for
    /// an update, a launch policy or the person key, a stray takeover, an outdated daemon's restart)
    /// within ``automaticStopWindow``. Each is a restart: the app starts the next daemon. Two DEV
    /// launches of one bundle that handed each other's daemon off restarted it 267 times in 7
    /// minutes (2026-12-01, try5): whatever a handoff's own guard misses, this bounds. A person's
    /// own restart never counts and is never refused.
    static let automaticStopLimit = 5
    static let automaticStopWindow: Duration = .seconds(600)

    /// When this launch stopped each home's daemon by itself (standardized paths), within the window.
    private let automaticStops = Mutex<[String: [ContinuousClock.Instant]]>([:])

    /// Claims one automatic stop of `home`'s daemon `pid` (`why`: for the log): false when this
    /// launch made ``automaticStopLimit`` of them within ``automaticStopWindow`` already, and the
    /// caller then keeps the daemon that runs. A claim counts whether or not the stop then happens.
    func claimAutomaticStop(home: URL, pid: Int32, why: String, at now: ContinuousClock.Instant = .now) -> Bool {
        let path = home.standardizedFileURL.path
        let claimed = automaticStops.withLock { stops in
            var recent = (stops[path] ?? []).filter { now - $0 < Self.automaticStopWindow }
            defer { stops[path] = recent.isEmpty ? nil : recent }
            guard recent.count < Self.automaticStopLimit else { return false }
            recent.append(now)
            return true
        }
        if !claimed {
            Self.logger.error("acpmux \(pid) \(why, privacy: .public), but this launch stopped the daemon of \(path, privacy: .public) \(Self.automaticStopLimit) times in the last \(String(describing: Self.automaticStopWindow), privacy: .public); it keeps running")
        }
        return claimed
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
