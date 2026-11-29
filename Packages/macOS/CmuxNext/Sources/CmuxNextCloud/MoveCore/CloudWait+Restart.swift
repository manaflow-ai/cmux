import CmuxNextWakeups

/// A start sent into the machine's acpmux restart (Cloud chat proof run 46245954782): the pauses are Rust's
/// (`wait::restart_pauses_ms`, op `cloud_move_restart_pauses`).
extension CloudWait {
    /// The pauses before each try again of a start its machine's acpmux refused as restarting (Rust
    /// `wait::restart_pauses_ms`), growing; none for any other failure.
    public nonisolated static func restartPauses(_ error: any Error) -> [Duration] {
        struct Reply: Decodable { var pausesMs: [Int] }
        return CloudMoveCore().call("restart_pauses", StartFailure(error), as: Reply.self)?.pausesMs.map { .milliseconds($0) } ?? []
    }

    /// ``retriedOnce(_:closed:relinkAfter:)`` that waits out the machine's acpmux restarting: a start refused
    /// `daemon.restarting` is tried again after each of ``restartPauses(_:)``'s growing pauses on `clock`, not once at
    /// once. The app keys a machine's acpmux by restarting it, and the start sent right after that restart answered went
    /// to the old acpmux while it stopped (Cloud chat proof run 46245954782, prod, 2026-11-29: the start 6 ms after
    /// "remote approvals on" and its one more try were both refused, and the new machine was deleted). Any other dropped
    /// link keeps its one relink and one more try; another failure, a cancellation or the pauses spent throws.
    public static func retriedThroughRestart<T>(_ start: () async throws -> T, closed: (any Error) -> Bool,
                                                relinkAfter relink: (any Error) async -> Bool,
                                                clock: any Clock<Duration> = ContinuousClock()) async throws -> T {
        func once() async throws -> T {
            try await retriedOnce(start, closed: { closed($0) && restartPauses($0).isEmpty }, relinkAfter: relink)
        }
        do {
            return try await once()
        } catch where !Task.isCancelled {
            var last = error
            let pauses = restartPauses(error)
            guard let first = pauses.first, let longest = pauses.max() else { throw error }
            var backoff = Backoff(initial: first, maximum: longest, multiplier: 2, jitter: 0)
            for _ in pauses {
                try await backoff.wait(owner: "cloud.start.restarting", clock: clock)
                do {
                    return try await once()
                } catch where !Task.isCancelled && !restartPauses(error).isEmpty {
                    last = error
                }
            }
            throw last
        }
    }
}
