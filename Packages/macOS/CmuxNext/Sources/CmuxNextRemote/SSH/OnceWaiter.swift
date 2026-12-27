import CmuxNextCompat

/// One continuation resumed at most once, by whichever comes first.
nonisolated final class OnceWaiter: Sendable {
    private let held = Mutex<CheckedContinuation<String, any Error>?>(nil)

    func hold(_ continuation: CheckedContinuation<String, any Error>) {
        held.withLock { $0 = continuation }
    }

    func resume(with result: Result<String, any Error>) {
        let continuation = held.withLock { held in
            defer { held = nil }
            return held
        }
        continuation?.resume(with: result)
    }
}
