import CmuxNextAgentActivity
import Foundation
import Observation
import Testing

/// `AgentLaneStore.set` keeps `chiefParticipants` incrementally per touched key rather than copying every lane in the
/// store, and `setIfChanged` avoids redundant whole-map lookups and copies on streamed turn-state updates.
@MainActor
@Suite struct AgentLaneStoreChiefCostTests {
    private static func lane(
        _ id: String,
        name: String? = nil,
        peer: String? = nil,
        step: String? = nil,
        chiefChildren: String? = nil,
        chiefParticipant: String? = nil
    ) -> AgentActivityLane {
        AgentActivityLane(
            id: id,
            name: name ?? id,
            title: "Task \(id) implementing streaming work",
            peer: peer,
            parent: "root-coordinator",
            state: .working,
            since: nil,
            error: nil,
            workspaceID: "ws-\(id)",
            harness: "claude",
            step: step,
            unread: false,
            project: "cmux",
            spawnedBy: "root-coordinator",
            cwd: "/Users/dev/Projects/cmux",
            pullRequests: ["https://github.com/manaflow-ai/cmux/pull/82754"],
            chat: "claude:\(id)",
            preview: "Streaming agent output token chunk for frame budget check",
            chiefChildren: chiefChildren,
            chiefParticipant: chiefParticipant,
            agentSession: "sess-\(id)",
            shortName: id,
            branch: "feat-cmux-next"
        )
    }

    private static func referenceOwners(_ lanes: [String: AgentActivityLane]) -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for lane in lanes.values {
            guard lane.peer == nil, let key = lane.chiefChildren, let chief = lane.chiefParticipant else { continue }
            result[key, default: []].insert(chief)
        }
        return result
    }

    private static func percentiles(_ samplesNs: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samplesNs.sorted()
        func at(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
            return sorted[idx] / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99), (sorted.last ?? 0) / 1_000_000.0)
    }

    @Test func chiefParticipantsFollowEachWriteAsAWholeRebuildWould() {
        let store = AgentLaneStore()
        var rng = SystemRandomNumberGenerator()
        for step in 0..<2_000 {
            let session = "s\(Int.random(in: 0..<32, using: &rng))"
            let remove = Int.random(in: 0..<5, using: &rng) == 0
            let hasTags = Bool.random(using: &rng)
            let isPeer = Int.random(in: 0..<6, using: &rng) == 0
            let lane: AgentActivityLane? = remove ? nil : Self.lane(
                session,
                peer: isPeer ? "remote-mac" : nil,
                chiefChildren: hasTags ? "k\(Int.random(in: 0..<8, using: &rng))" : nil,
                chiefParticipant: hasTags ? "chief-\(Int.random(in: 0..<4, using: &rng))" : nil
            )
            if step.isMultiple(of: 2) {
                store.set(session, lane)
            } else {
                store.setIfChanged(session, lane)
            }
            let expected = Self.referenceOwners(store.lanes)
            #expect(Set(store.chiefParticipants.keys) == Set(expected.keys), "step \(step)")
            for (key, chief) in store.chiefParticipants {
                #expect(expected[key]?.contains(chief) == true, "step \(step) key \(key)")
            }
        }
        // Whole-store write rebuilds index cleanly; incremental updates continue accurately.
        store.lanes = [
            "a": Self.lane("a", chiefChildren: "shared", chiefParticipant: "c1"),
            "b": Self.lane("b", chiefChildren: "shared", chiefParticipant: "c2"),
        ]
        #expect(store.chiefParticipants["shared"] == "c1" || store.chiefParticipants["shared"] == "c2")
        let firstWinner = store.chiefParticipants["shared"]
        let toRemove = firstWinner == "c1" ? "a" : "b"
        let survivor = firstWinner == "c1" ? "c2" : "c1"
        store.set(toRemove, nil)
        #expect(store.chiefParticipants["shared"] == survivor)
        store.set(toRemove == "a" ? "b" : "a", nil)
        #expect(store.chiefParticipants.isEmpty)
    }

    @Test func setIfChangedSkipsUnchangedLaneWithoutRevisionOrNotification() {
        let store = AgentLaneStore()
        let initial = Self.lane("s1", step: "running", chiefChildren: "k1", chiefParticipant: "c1")
        store.setIfChanged("s1", initial)
        let rev = store.revision
        nonisolated(unsafe) var notified = false
        withObservationTracking {
            _ = store.lanes
        } onChange: {
            notified = true
        }
        store.setIfChanged("s1", initial)
        #expect(store.revision == rev)
        #expect(!notified)
        store.setIfChanged("missing", nil)
        #expect(store.revision == rev)
        #expect(!notified)
    }

    @Test func chiefOwnershipFlipAndStreamedStepsStayWellWithin120HzBudget() {
        let store = AgentLaneStore()
        var lanes: [String: AgentActivityLane] = [:]
        for i in 0..<3_000 {
            lanes["peer\(i)"] = Self.lane("peer\(i)", peer: "worker-\(i % 10)", step: "idle")
        }
        for i in 0..<300 {
            lanes["chat\(i)"] = Self.lane(
                "chat\(i)",
                step: "thinking",
                chiefChildren: i < 30 ? "child-key-\(i)" : nil,
                chiefParticipant: i < 30 ? "chief-\(i % 5)" : nil
            )
        }
        store.lanes = lanes
        let clock = ContinuousClock()

        var flipSamples: [Double] = []
        flipSamples.reserveCapacity(120)
        for i in 0..<120 {
            let id = "chat\(i % 30)"
            let next = Self.lane(
                id,
                step: "step-\(i)",
                chiefChildren: "child-key-\(i % 30)",
                chiefParticipant: "chief-\((i + 1) % 7)"
            )
            let d = clock.measure { store.setIfChanged(id, next) }
            flipSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let flip = Self.percentiles(flipSamples)

        let unchanged = store.lanes["chat100"]!
        var unchangedSamples: [Double] = []
        unchangedSamples.reserveCapacity(400)
        for _ in 0..<400 {
            let d = clock.measure { store.setIfChanged("chat100", unchanged) }
            unchangedSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let unch = Self.percentiles(unchangedSamples)

        var stepSamples: [Double] = []
        stepSamples.reserveCapacity(400)
        for i in 0..<400 {
            let id = "chat\(30 + (i % 50))"
            let next = Self.lane(id, step: "streaming-step-\(i)")
            let d = clock.measure { store.setIfChanged(id, next) }
            stepSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let stp = Self.percentiles(stepSamples)

        print(String(format: "AFTER chief_ownership_flip (3300 lanes): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", flip.p50, flip.p95, flip.p99, flip.max))
        print(String(format: "AFTER unchanged_lane_delivery (3300 lanes): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", unch.p50, unch.p95, unch.p99, unch.max))
        print(String(format: "AFTER streamed_step_update (3300 lanes): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", stp.p50, stp.p95, stp.p99, stp.max))

        // Generous for loaded CI runners; 120Hz frame budget is 8.33 ms, and incremental flip is O(1).
        #expect(flip.p95 < 0.5, "chief ownership flip p95=\(flip.p95) ms")
        #expect(unch.p95 < 0.1, "unchanged lane delivery p95=\(unch.p95) ms")
        #expect(stp.p95 < 0.2, "streamed step update p95=\(stp.p95) ms")
    }
}
