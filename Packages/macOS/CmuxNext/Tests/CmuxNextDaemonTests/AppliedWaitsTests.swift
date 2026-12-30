@testable import CmuxNextDaemon
import Testing

@MainActor
struct AppliedWaitsTests {
    @Test func holdDeduplicatesAndEnforcesHeldLimitInFifoOrder() {
        var waits = AppliedWaits()
        let t1 = ClientTransactionID(rawValue: "tx-1")
        let t2 = ClientTransactionID(rawValue: "tx-2")

        waits.hold(t1, at: 10)
        waits.hold(t1, at: 20)
        waits.hold(t2, at: 30)
        #expect(waits.held.count == 2)
        #expect(waits.held[0].transaction == t1)
        #expect(waits.held[0].sequence == 10)

        for i in 3...(AppliedWaits.heldLimit + 5) {
            waits.hold(ClientTransactionID(rawValue: "tx-\(i)"), at: UInt64(i))
        }
        #expect(waits.held.count == AppliedWaits.heldLimit)
        #expect(waits.held.first?.transaction == ClientTransactionID(rawValue: "tx-6"))

        // An evicted transaction can be held again cleanly.
        waits.hold(t1, at: 999)
        #expect(waits.held.count == AppliedWaits.heldLimit)
        #expect(waits.held.last?.transaction == t1)
    }

    @Test func takeCoveredPartitionsInOrderAndKeepsSetSynced() {
        var waits = AppliedWaits()
        let a = ClientTransactionID(rawValue: "a")
        let b = ClientTransactionID(rawValue: "b")
        let c = ClientTransactionID(rawValue: "c")
        let d = ClientTransactionID(rawValue: "d")

        waits.hold(a, at: 5)
        waits.hold(b, at: nil)
        waits.hold(c, at: 12)
        waits.hold(d, at: 8)

        let first = waits.takeCovered(appliedSequence: 8, snapshot: false)
        #expect(first == [a, d])
        #expect(waits.held.map(\.transaction) == [b, c])

        // Re-holding a previously taken transaction must succeed (set stayed in sync).
        waits.hold(a, at: 20)
        #expect(waits.held.map(\.transaction) == [b, c, a])

        // Snapshot clears nil-sequence and covered sequences while leaving higher ones.
        let second = waits.takeCovered(appliedSequence: 15, snapshot: true)
        #expect(second == [b, c])
        #expect(waits.held.map(\.transaction) == [a])

        // connectionReplaced clears sequences so next snapshot covers all remaining entries.
        waits.connectionReplaced()
        #expect(waits.held.first?.sequence == nil)
        let withoutSnapshot = waits.takeCovered(appliedSequence: 1, snapshot: false)
        #expect(withoutSnapshot.isEmpty)
        let withSnapshot = waits.takeCovered(appliedSequence: 1, snapshot: true)
        #expect(withSnapshot == [a])
        #expect(waits.held.isEmpty)
    }

    @Test func takeWaitersEvaluatesPredicateOncePerWaiterAndPreservesOrder() {
        var waits = AppliedWaits()
        var ran: [String] = []
        for i in 1...4 {
            let tx = ClientTransactionID(rawValue: "w-\(i)")
            waits.waiters.append(.init(transaction: tx, sequence: UInt64(i)) { ran.append(tx.rawValue) })
        }

        var evalCount = 0
        let due = waits.take { waiter in
            evalCount += 1
            return (waiter.sequence ?? 0).isMultiple(of: 2)
        }
        #expect(evalCount == 4)
        #expect(due.map(\.transaction.rawValue) == ["w-2", "w-4"])
        #expect(waits.waiters.map(\.transaction.rawValue) == ["w-1", "w-3"])
        for waiter in due { waiter.body() }
        #expect(ran == ["w-2", "w-4"])
    }
}
