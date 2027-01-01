@testable import CmuxNextHibernation
import Testing

struct WorkspacePrewarmLedgerTests {
    @Test func addContainsRemoveAndCapacityEvictionStaySynced() {
        var ledger = WorkspacePrewarmLedger()
        let t0 = ContinuousClock().now

        #expect(!ledger.contains("w1"))
        #expect(ledger.add("w1", at: t0, capacity: 2).isEmpty)
        #expect(ledger.add("w2", at: t0 + .seconds(1), capacity: 2).isEmpty)
        #expect(ledger.contains("w1"))
        #expect(ledger.contains("w2"))

        // Re-adding w1 moves it to newest without evicting w2.
        #expect(ledger.add("w1", at: t0 + .seconds(2), capacity: 2).isEmpty)
        #expect(ledger.ids == ["w2", "w1"])

        // Adding w3 evicts oldest (w2).
        #expect(ledger.add("w3", at: t0 + .seconds(3), capacity: 2) == ["w2"])
        #expect(!ledger.contains("w2"))
        #expect(ledger.ids == ["w1", "w3"])

        ledger.remove("w1")
        #expect(!ledger.contains("w1"))
        #expect(ledger.ids == ["w3"])
    }

    @Test func removeWhereEvaluatesPredicateOnceAndExpireComputesNextInSinglePass() {
        var ledger = WorkspacePrewarmLedger()
        let t0 = ContinuousClock().now
        _ = ledger.add("a", at: t0, capacity: 5)
        _ = ledger.add("b", at: t0 + .seconds(5), capacity: 5)
        _ = ledger.add("c", at: t0 + .seconds(10), capacity: 5)
        _ = ledger.add("d", at: t0 + .seconds(20), capacity: 5)

        var evals = 0
        let removed = ledger.remove { id in
            evals += 1
            return id == "b"
        }
        #expect(evals == 4)
        #expect(removed == ["b"])
        #expect(!ledger.contains("b"))
        #expect(ledger.ids == ["a", "c", "d"])

        // At t0 + 30s with 30s grace: "a" expires; next deadline is "c" at t0 + 40s.
        let expired = ledger.expire(at: t0 + .seconds(30), grace: .seconds(30))
        #expect(expired.gone == ["a"])
        #expect(expired.next == t0 + .seconds(40))
        #expect(!ledger.contains("a"))
        #expect(ledger.ids == ["c", "d"])

        // Expiring everything returns nil next deadline.
        let allGone = ledger.expire(at: t0 + .seconds(60), grace: .seconds(30))
        #expect(allGone.gone == ["c", "d"])
        #expect(allGone.next == nil)
        #expect(ledger.ids.isEmpty)
    }
}
