import Foundation

/// Tracks `.resync`-deferred transaction confirmations and `whenApplied` waiters so
/// echoed transactions and waiters only settle once a covering snapshot or event
/// sequence has actually landed on `DaemonStore`.
@MainActor
struct DeferredConfirmationQueue {
    struct Pending {
        var transaction: ClientTransactionID
        var sequence: UInt64?
        var generation: UInt64
    }

    struct Waiter {
        var transaction: ClientTransactionID
        var sequence: UInt64?
        var registeredGeneration: UInt64
        var body: @MainActor () -> Void
    }

    var pending: [Pending] = []
    var waiters: [Waiter] = []
    var snapshotGeneration: UInt64 = 0
    var drainAll = false

    mutating func beginResync() -> UInt64 {
        snapshotGeneration &+= 1
        return snapshotGeneration
    }

    mutating func deferConfirmation(_ transaction: ClientTransactionID, sequence: UInt64?,
                                    confirmed: [ClientTransactionID], limit: Int) {
        guard !confirmed.contains(transaction) else { return }
        if let index = pending.firstIndex(where: { $0.transaction == transaction }) {
            if let sequence {
                pending[index].sequence = max(pending[index].sequence ?? 0, sequence)
            }
            pending[index].generation = snapshotGeneration
        } else {
            pending.append(Pending(transaction: transaction, sequence: sequence, generation: snapshotGeneration))
            if pending.count > limit { pending.removeFirst(pending.count - limit) }
        }
    }

    mutating func removePending(_ transaction: ClientTransactionID) {
        pending.removeAll { $0.transaction == transaction }
    }

    mutating func clearPending() {
        pending.removeAll()
    }

    mutating func takeSettled(through sequence: UInt64) -> [ClientTransactionID] {
        guard !pending.isEmpty else { return [] }
        let isDue: (Pending) -> Bool = { $0.sequence.map { $0 <= sequence } ?? false }
        let due = pending.filter(isDue).map(\.transaction)
        if !due.isEmpty { pending.removeAll(where: isDue) }
        return due
    }

    /// Extracts pending `.resync` confirmations covered by a landing snapshot.
    /// Earlier snapshots (`startedGeneration` / `covering`) never confirm newer transactions.
    mutating func takeCovered(covering: UInt64?, startedGeneration: UInt64?) -> [ClientTransactionID] {
        guard !pending.isEmpty else { return [] }
        let isCovered: (Pending) -> Bool = { item in
            if let seq = item.sequence {
                guard let covering else { return startedGeneration == nil }
                return seq <= covering
            }
            guard let startedGeneration else { return true }
            return item.generation < startedGeneration
        }
        let due = pending.filter(isCovered).map(\.transaction)
        if !due.isEmpty { pending.removeAll(where: isCovered) }
        return due
    }

    mutating func appendWaiter(transaction: ClientTransactionID, sequence: UInt64?, body: @escaping @MainActor () -> Void) {
        waiters.append(Waiter(transaction: transaction, sequence: sequence, registeredGeneration: snapshotGeneration, body: body))
    }

    func awaitsNow(_ envelope: DaemonEventEnvelope) -> Bool {
        let echo = envelope.event.clientTransactionID
        return waiters.contains { waiter in
            (echo != nil && waiter.transaction == echo) || waiter.sequence.map { envelope.sequence <= $0 } == true
        }
    }

    mutating func takeDueWaiters(transaction: ClientTransactionID?, appliedSequence: UInt64,
                                 confirmed: [ClientTransactionID], snapshot: Bool,
                                 snapshotGeneration: UInt64?, all: Bool) -> [@MainActor () -> Void] {
        guard !waiters.isEmpty else { return [] }
        let isDue: (Waiter) -> Bool = { waiter in
            if all { return true }
            if let transaction { return waiter.transaction == transaction }
            if confirmed.contains(waiter.transaction) { return true }
            guard let sequence = waiter.sequence else {
                guard snapshot else { return false }
                guard let snapshotGeneration else { return true }
                return waiter.registeredGeneration < snapshotGeneration
            }
            return appliedSequence >= sequence
        }
        let due = waiters.filter(isDue).map(\.body)
        if !due.isEmpty { waiters.removeAll(where: isDue) }
        return due
    }
}
