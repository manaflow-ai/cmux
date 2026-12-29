import Foundation

/// The value of a read, or nil once a limit passes. The read is cancelled then, and an answer that comes
/// later anyway is dropped: a read that ignores cancellation never holds the page that waits for it.
@MainActor
final class FirstOf<Value: Sendable> {
    private var given = false
    private var waiting: CheckedContinuation<Value?, Never>?

    static func value(within limit: Duration, _ read: @escaping @MainActor () async -> Value?) async -> Value? {
        let first = FirstOf()
        return await withCheckedContinuation { continuation in
            first.waiting = continuation
            // task-owner: one bounded read; whichever ends first cancels the other
            let reading = Task { @MainActor in first.give(await read()) }
            // task-owner: the read's limit; it ends with the read
            let limiting = Task { @MainActor in
                try? await Task.sleep(for: limit)
                if first.give(nil) { reading.cancel() }
            }
            // task-owner: ends the limit once the read answered
            Task { @MainActor in
                _ = await reading.value
                limiting.cancel()
            }
        }
    }

    /// Whether this was the first answer.
    @discardableResult
    private func give(_ value: Value?) -> Bool {
        guard !given else { return false }
        given = true
        waiting?.resume(returning: value)
        waiting = nil
        return true
    }
}
