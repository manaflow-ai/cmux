import CmuxNextCompat
import Foundation

nonisolated struct SubscriptionState: Sendable {
    var owner: UUID?
    var channel: RemoteDeviceChannel?

    init(owner: UUID? = nil, channel: RemoteDeviceChannel? = nil) {
        self.owner = owner
        self.channel = channel
    }
}

nonisolated final class RemoteSubscriptionLock: Sendable {
    private struct State {
        var held = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func acquire() async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                guard !state.held else {
                    state.waiters.append(continuation)
                    return false
                }
                state.held = true
                return true
            }
            if ready { continuation.resume() }
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiters.isEmpty else {
                state.held = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}
