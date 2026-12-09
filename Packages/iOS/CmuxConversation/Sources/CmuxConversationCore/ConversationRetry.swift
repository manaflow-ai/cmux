import Foundation

/// Retries a read the person is waiting on instead of asking them to try again
/// (scripts/cmux-next/check-retry-prompts.py): jittered exponential backoff (0.5 s, 1 s, 2 s, 4 s,
/// each between 75 and 125 percent of that), stopping before the waits would pass ``bound``, then
/// rethrowing the last failure for the caller's one quiet line. A video that will not play and an
/// iCloud video that will not download use it.
public struct ConversationRetry {
    public init() {}
    /// The shared quiet bound (schemas/notice-timing/notice-timing.json `connectionQuietMs`): a
    /// network blip heals under it, and a read still failing past it has failed.
    public static let bound: Duration = .milliseconds(10_000)
    /// The first wait; each later one doubles it.
    static let firstWait: Duration = .milliseconds(500)

    /// `attempt`'s value, or its last failure once `retrying` says no or the next wait would pass
    /// `bound`. Cancellation ends it at once. `jitter` and `sleep` are for tests.
    public static func run<Value>(
        isolation: isolated (any Actor)? = #isolation,
        bound: Duration = bound,
        retrying: (any Error) -> Bool = { _ in true },
        jitter: () -> Double = { Double.random(in: 0.75...1.25) },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        _ attempt: () async throws -> Value
    ) async throws -> Value {
        var waited: Duration = .zero
        var wait = firstWait
        while true {
            do {
                return try await attempt()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let next = wait * jitter()
                guard retrying(error), waited + next <= bound, !Task.isCancelled else { throw error }
                try await sleep(next)
                waited += next
                wait *= 2
            }
        }
    }
}
