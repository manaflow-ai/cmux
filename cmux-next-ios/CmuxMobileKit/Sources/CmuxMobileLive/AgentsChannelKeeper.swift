import Foundation

/// Reopens a Mac's agents channel (``AcpmuxHub``) that failed to bind or closed while its link
/// stayed up (I62). Aziz, 2026-12-03: "Agents on Aziz's MacBook Pro (NIGHTLY) aren't connected.
/// Try again in a moment." stayed on the phone after the Mac app restarted its agents, because
/// nothing opened another channel until the whole link redialed or the person pressed Retry.
///
/// One loop at a time: each try waits its delay (``delays``), then stops when the hub is ready or
/// `canTry` says no (the link went down, the Mac went away: the next link binds its own channel),
/// leaves a bind already in flight to end (ready, or down, which comes back here), and otherwise
/// opens and binds a fresh channel with `reopen`.
@MainActor
public final class AgentsChannelKeeper {
    /// Quick at first (a Mac app that just restarted its agents is back in a second or two),
    /// then every 15 s.
    public nonisolated static let delays: [Duration] = [
        .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15),
    ]

    /// After a daemon take-over (``AcpmuxHub/downByRestart``, RFD 0082 path 5): the first try at
    /// once, then every 250 ms while the next daemon binds (a take-over's gap is under 5 s), then
    /// ``delays``. The old daemon told the phone it restarts, so waiting on the backoff only
    /// added to the gap.
    public nonisolated static let restartDelays: [Duration] =
        [.zero] + Array(repeating: .milliseconds(250), count: 20) + delays

    /// The wait before try `attempt` (0 first).
    nonisolated static func delay(attempt: Int, restarting: Bool) -> Duration {
        let steps = restarting ? restartDelays : delays
        return steps[min(attempt, steps.count - 1)]
    }

    private var task: Task<Void, Never>?
    /// Whether the loop now runs on ``restartDelays``.
    private var quick = false
    private var generation = 0

    public nonisolated init() {}

    /// Whether a loop runs now.
    public var isKeeping: Bool { task != nil }

    /// Starts reopening `hub`'s channel, unless a loop already runs. A channel that ended for a
    /// daemon take-over (``AcpmuxHub/downByRestart``) is reopened at once, and a loop already
    /// waiting on its backoff starts over on ``restartDelays``.
    public func keep(_ hub: AcpmuxHub, clock: any Clock<Duration>,
                     canTry: @escaping @MainActor @Sendable () -> Bool,
                     reopen: @escaping @MainActor @Sendable () async -> Void) {
        let restarting = hub.downByRestart
        if task != nil {
            guard restarting, !quick else { return }
            task?.cancel()
        }
        quick = restarting
        generation &+= 1
        let mine = generation
        task = Task { @MainActor [weak self, weak hub] in
            defer { if self?.generation == mine { self?.task = nil } }
            var attempt = 0
            while !Task.isCancelled {
                let delay = Self.delay(attempt: attempt, restarting: restarting)
                attempt += 1
                if delay > .zero { try? await clock.sleep(for: delay) }
                guard !Task.isCancelled, let current = hub, canTry(), !current.isReady else { return }
                // A bind in flight (the link's own first one over a slow relay, or a stall's
                // recovery) is never cut short: it ends ready, or down, which comes back here.
                // Nor is a read's recovery opening its channel (a take-over cuts the reads in
                // flight, and each recovers the channel at once too).
                if current.connection != nil || current.recovering != nil { continue }
                await reopen()
                if current.isReady { return }
            }
        }
    }

    /// Stops the loop (a new link binds its own channel; the Mac went away).
    public func stop() {
        task?.cancel()
        task = nil
    }
}
