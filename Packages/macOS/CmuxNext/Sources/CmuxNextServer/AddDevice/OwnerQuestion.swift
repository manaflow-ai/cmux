import CmuxNextCompat
public import CmuxNextSettings
import CmuxNextWakeups

private final class AuthReply: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<OwnerAnswer, Never>?, finished: Bool)>((nil, false))

    nonisolated func install(_ continuation: CheckedContinuation<OwnerAnswer, Never>) {
        let resume = state.withLock { state -> Bool in
            if state.finished { return true }
            state.continuation = continuation
            return false
        }
        if resume { continuation.resume(returning: .takenAway) }
    }

    nonisolated func finish(_ answer: OwnerAnswer) {
        let continuation = state.withLock { state -> CheckedContinuation<OwnerAnswer, Never>? in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: answer)
    }
}

extension OwnerAnswer {
    /// One question through `evaluate`; the end of the calling task takes it away through `takeAway`.
    @MainActor
    public static func question(evaluate: @MainActor (@escaping @Sendable (Bool, (any Error)?) -> Void) -> Void,
                                takeAway: @escaping @MainActor @Sendable () -> Void) async -> OwnerAnswer {
        let reply = AuthReply()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<OwnerAnswer, Never>) in
                reply.install(continuation)
                // The reply runs on a LocalAuthentication queue, never the main actor.
                evaluate { success, error in reply.finish(.of(success, error)) }
            }
        }, onCancel: {
            MainDelivery().run(takeAway)
            reply.finish(.takenAway)
        })
    }
}
