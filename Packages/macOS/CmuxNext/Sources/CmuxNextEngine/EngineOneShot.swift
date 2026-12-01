import CmuxNextCompat

/// A value set once that any number of tasks wait for: the engine's exit, or the first answer of
/// its start (ready, exit or deadline). The first ``resolve(_:)`` wins; later ones do nothing.
/// Waiting does not end on cancellation: every one-shot here is always resolved (the process
/// always ends, the start always has a deadline).
nonisolated final class EngineOneShot<Value: Sendable>: Sendable {
    private enum Slot {
        case waiting([CheckedContinuation<Value, Never>])
        case done(Value)
    }

    private let slot = Mutex(Slot.waiting([]))

    init() {}

    /// Sets the value and wakes every waiter; true when this call set it.
    @discardableResult
    func resolve(_ value: Value) -> Bool {
        let waiters: [CheckedContinuation<Value, Never>]? = slot.withLock { slot in
            guard case .waiting(let waiters) = slot else { return nil }
            slot = .done(value)
            return waiters
        }
        guard let waiters else { return false }
        for waiter in waiters { waiter.resume(returning: value) }
        return true
    }

    /// The value, once set.
    var value: Value {
        get async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
                let now: Value? = slot.withLock { slot in
                    switch slot {
                    case .done(let value):
                        return value
                    case .waiting(var waiters):
                        waiters.append(continuation)
                        slot = .waiting(waiters)
                        return nil
                    }
                }
                if let now { continuation.resume(returning: now) }
            }
        }
    }

    /// The value when it is set, nil before.
    var current: Value? {
        slot.withLock { slot in
            if case .done(let value) = slot { return value }
            return nil
        }
    }
}
