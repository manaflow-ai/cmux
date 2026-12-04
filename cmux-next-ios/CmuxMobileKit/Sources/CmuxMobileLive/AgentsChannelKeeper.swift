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

    private var task: Task<Void, Never>?
    private var generation = 0

    public nonisolated init() {}

    /// Whether a loop runs now.
    public var isKeeping: Bool { task != nil }

    /// Starts reopening `hub`'s channel, unless a loop already runs.
    public func keep(_ hub: AcpmuxHub, clock: any Clock<Duration>,
                     canTry: @escaping @MainActor @Sendable () -> Bool,
                     reopen: @escaping @MainActor @Sendable () async -> Void) {
        guard task == nil else { return }
        generation &+= 1
        let mine = generation
        task = Task { @MainActor [weak self, weak hub] in
            defer { if self?.generation == mine { self?.task = nil } }
            var attempt = 0
            while !Task.isCancelled {
                let delay = Self.delays[min(attempt, Self.delays.count - 1)]
                attempt += 1
                try? await clock.sleep(for: delay)
                guard !Task.isCancelled, let current = hub, canTry(), !current.isReady else { return }
                // A bind in flight (the link's own first one over a slow relay, or a stall's
                // recovery) is never cut short: it ends ready, or down, which comes back here.
                if current.connection != nil { continue }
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
