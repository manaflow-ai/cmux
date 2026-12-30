import Foundation

/// A store's read-your-writes waiters (``DaemonStore/whenApplied(_:reaching:_:)``) and the transaction echoes that
/// confirm nothing yet.
///
/// The daemon echoes a command's client transaction on the event that reports its result. When the store cannot
/// apply that event exactly, it resyncs, and until the snapshot lands its records still hold the state from before
/// the command. A tab dropped on a pane's edge, between columns or on the sidebar is that case every time: its
/// `tab-changed` names a pane the records have never held. Running the waiters on such an echo told every caller
/// "the store holds the result" one snapshot early: a drag ended its presentation on the old records, so the dropped
/// tab grew back into its old strip and only then moved (2026-12-07: about 0.5 s with 1,480 workspaces, the time of
/// the snapshot). Such an echo is held here instead and confirms once the store applied a snapshot that covers its
/// event, as an intent's echo already settles (``DaemonStore/settleIntentOnEcho(_:needsResync:sequence:)``).
@MainActor struct AppliedWaits {
    /// One ``DaemonStore/whenApplied(_:reaching:_:)`` call that has not run yet.
    struct Waiter {
        var transaction: ClientTransactionID
        var sequence: UInt64?
        var body: @MainActor () -> Void
    }

    /// The most echoes held at once; an older one is dropped (its waiters still run at their barrier or a snapshot).
    static let heldLimit = 256

    var waiters: [Waiter] = []
    /// Echoes whose event needed a resync, oldest first, with that event's sequence (nil: it had none, so the
    /// next snapshot covers it).
    private(set) var held: [(transaction: ClientTransactionID, sequence: UInt64?)] = []
    private var heldTransactions: Set<ClientTransactionID> = []

    /// Holds `transaction`'s echo, carried by the event at `sequence` that the store could not apply.
    mutating func hold(_ transaction: ClientTransactionID, at sequence: UInt64?) {
        guard heldTransactions.insert(transaction).inserted else { return }
        held.append((transaction, sequence))
        while held.count > Self.heldLimit {
            let dropped = held.removeFirst()
            heldTransactions.remove(dropped.transaction)
        }
    }

    /// Takes the held echoes whose result the records now hold: the store applied every event up to the echo's own
    /// (`appliedSequence`, which a resync advances to its snapshot's barrier), or, for an echo without a sequence, a
    /// snapshot was just applied (`snapshot`).
    mutating func takeCovered(appliedSequence: UInt64, snapshot: Bool) -> [ClientTransactionID] {
        guard held.contains(where: { $0.sequence.map { appliedSequence >= $0 } ?? snapshot }) else { return [] }
        var covered: [ClientTransactionID] = []
        var remaining: [(transaction: ClientTransactionID, sequence: UInt64?)] = []
        remaining.reserveCapacity(held.count)
        for entry in held {
            if entry.sequence.map({ appliedSequence >= $0 }) ?? snapshot {
                covered.append(entry.transaction)
                heldTransactions.remove(entry.transaction)
            } else {
                remaining.append(entry)
            }
        }
        held = remaining
        return covered
    }

    /// A new connection numbers its events from its own serial, so a held echo's sequence no longer compares: the
    /// new connection's first snapshot covers it.
    mutating func connectionReplaced() {
        held = held.map { ($0.transaction, nil) }
    }

    /// Takes the waiters `isDue` picks, in the order they were added.
    mutating func take(where isDue: (Waiter) -> Bool) -> [Waiter] {
        guard !waiters.isEmpty else { return [] }
        var due: [Waiter] = []
        var remaining: [Waiter] = []
        remaining.reserveCapacity(waiters.count)
        for waiter in waiters {
            if isDue(waiter) {
                due.append(waiter)
            } else {
                remaining.append(waiter)
            }
        }
        if !due.isEmpty { waiters = remaining }
        return due
    }
}
