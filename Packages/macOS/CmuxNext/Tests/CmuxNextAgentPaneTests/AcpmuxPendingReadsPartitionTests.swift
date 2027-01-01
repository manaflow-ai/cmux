import CmuxNextAgentPane
import Testing

@MainActor
struct AcpmuxPendingReadsPartitionTests {
    @Test func localFirstSinglePassPreservesRelativeOrderForLocalAndRemoteRows() {
        let rows: [[String: Any]] = [
            ["sessionId": "r1", "peer": "mac-b"],
            ["sessionId": "l1"],
            ["sessionId": "r2", "peer": "mac-c"],
            ["sessionId": "l2", "peer": ""],
            ["sessionId": "l3"],
        ]
        let ordered = AcpmuxPendingReads.localFirst(rows)
        let ids = ordered.compactMap { $0["sessionId"] as? String }
        #expect(ids == ["l1", "l2", "l3", "r1", "r2"])

        // Fast-path: all local and all remote inputs preserve exact order.
        let allLocal: [[String: Any]] = [["sessionId": "a"], ["sessionId": "b"]]
        #expect(AcpmuxPendingReads.localFirst(allLocal).compactMap { $0["sessionId"] as? String } == ["a", "b"])
        let allRemote: [[String: Any]] = [["sessionId": "x", "peer": "p"], ["sessionId": "y", "peer": "q"]]
        #expect(AcpmuxPendingReads.localFirst(allRemote).compactMap { $0["sessionId"] as? String } == ["x", "y"])
    }

    @Test func joinedWaitersAllReceiveResolvedAnswer() async {
        let reads = AcpmuxPendingReads(width: 2, deadline: .seconds(5))
        let rows: [[String: Any]] = [
            ["sessionId": "shared"],
            ["sessionId": "shared"],
        ]
        var readCalls = 0
        let results = await reads.pending(of: rows) { session in
            readCalls += 1
            return ["pending": [["permissionId": "perm-\(session)", "request": ["kind": "allow"]]]]
        }
        #expect(results.count == 2)
        #expect(readCalls >= 1)
        for item in results {
            #expect(item.pending.count == 1)
        }
    }
}
