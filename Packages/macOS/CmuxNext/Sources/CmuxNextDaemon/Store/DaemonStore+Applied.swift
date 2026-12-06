import Foundation

/// Transaction echoes and read-your-writes waiters: what runs once the
/// store holds the daemon's result of a command.
extension DaemonStore {
    var snapshotGeneration: UInt64 {
        get { confirmations.snapshotGeneration }
        set { confirmations.snapshotGeneration = newValue }
    }

    /// The daemon echoed `transaction`: record it and run its waiters.
    func confirm(_ transaction: ClientTransactionID) {
        confirmations.removePending(transaction)
        guard !confirmedTransactions.contains(transaction) else { return }
        confirmedTransactions.append(transaction)
        if confirmedTransactions.count > transactionLimit {
            confirmedTransactions.removeFirst(confirmedTransactions.count - transactionLimit)
        }
        onTransactionConfirmed?(transaction)
        // Inside a batch the waiters run once the whole batch is applied.
        if applyDepth == 0 { runAppliedWaiters(transaction) }
    }

    /// Runs `body` once the store holds the daemon's result of
    /// `transaction`: when its echo is applied, at once if it already was,
    /// when the store applied every event up to `sequence`, or at the next
    /// snapshot requested after registration.
    public func whenApplied(_ transaction: ClientTransactionID, reaching sequence: UInt64? = nil,
                            _ body: @escaping @MainActor () -> Void) {
        if let stage, stage.holds(through: sequence, echo: transaction) { stage.commitAll() }
        if confirmedTransactions.contains(transaction) { return body() }
        if let sequence, appliedSequence >= sequence { return body() }
        confirmations.appendWaiter(transaction: transaction, sequence: sequence, body: body)
    }

    /// Returns once the store holds the daemon's result of `transaction`
    /// (`whenApplied` with the connection's event sequence after the reply).
    public func applied(_ transaction: ClientTransactionID, connection: DaemonConnection?) async {
        guard let connection, let sequence = await connection.eventSequence() else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            whenApplied(transaction, reaching: sequence) { done.resume() }
        }
    }

    /// Runs every waiter that is due once the store is outside a batch/overlay lift.
    func runAppliedWaiters(_ transaction: ClientTransactionID?, snapshot: Bool = false, snapshotGeneration: UInt64? = nil, all: Bool = false) {
        guard applyDepth == 0, !overlayLifted else { return }
        let due = confirmations.takeDueWaiters(
            transaction: transaction, appliedSequence: appliedSequence,
            confirmed: confirmedTransactions, snapshot: snapshot,
            snapshotGeneration: snapshotGeneration, all: all
        )
        for body in due { body() }
    }

    /// Runs the due waiters, or every waiter after a disconnect.
    func flushAppliedWaiters() {
        guard applyDepth == 0, !overlayLifted else { return }
        let all = confirmations.drainAll
        confirmations.drainAll = false
        if all { confirmations.clearPending() }
        runAppliedWaiters(nil, all: all)
    }
}
