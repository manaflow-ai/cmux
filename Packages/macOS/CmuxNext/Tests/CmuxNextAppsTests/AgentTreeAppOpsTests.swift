import CmuxNextApps
import Testing

/// The custom pane's agent tree is a separate read, never a Chief control operation.
@MainActor
struct AgentTreeAppOpsTests {
    private func request(_ params: AppJSON = [:], op: String = "agent_tree.list") -> AppHostCapabilityRequest {
        AppHostCapabilityRequest(app: "local/tree-test", op: op, params: params, origin: "script")
    }

    @Test func listReturnsOnlyStructuralFieldsAndVisibleSlots() async throws {
        let snapshot = AgentTreeSnapshot(
            chiefs: [AgentTreeNode(id: "chief:0123abcd", kind: "chief", state: "working")],
            nodes: [
                AgentTreeNode(id: "sub", kind: "subagent", parentID: "chief:0123abcd", state: "input"),
                AgentTreeNode(id: "a", kind: "compactor", parentID: "chief:0123abcd", state: "idle", slot: 7),
                AgentTreeNode(id: "b", kind: "compactor", parentID: "chief:0123abcd", state: "working"),
            ]
        )
        let ops = AgentTreeAppOps { snapshot }
        #expect(ops.families == ["agent_tree"])
        let value = try await ops.handle(request())
        let nodes = try #require(value["nodes"]?.arrayValue)
        #expect(nodes.count == 3)
        #expect(nodes[0] == ["id": "sub", "kind": "subagent", "state": "input", "parent_id": "chief:0123abcd"])
        #expect(nodes[1]["slot"] == 7)
        #expect(nodes[2]["slot"] == AppJSON.null)
        #expect(value["chiefs"]?.arrayValue?.first?["id"] == "chief:0123abcd")
        #expect(value["compaction"] == ["active": 2, "slots": .array([nodes[1], nodes[2]])])
    }

    @Test func emptyWatchAndNullParams() async throws {
        let ops = AgentTreeAppOps { AgentTreeSnapshot(chiefs: [], nodes: []) }
        let empty = try await ops.handle(request())
        let omitted = try await ops.handle(request(.null))
        #expect(omitted == empty)
        #expect(empty == ["chiefs": [], "nodes": [], "compaction": ["active": 0, "slots": []]])
    }

    @Test func unknownParamsAndOtherOpsAreRefused() async {
        let ops = AgentTreeAppOps { AgentTreeSnapshot(chiefs: [], nodes: []) }
        for call in [request(["limit": 3]), request("invalid"), request(op: "agent_tree.write"), request(op: "chief.list")] {
            do {
                _ = try await ops.handle(call)
                Issue.record("expected a refusal")
            } catch {
                #expect(error.code == (call.op == "agent_tree.list" ? "validation.invalid" : "operation.unsupported"))
            }
        }
        let router = AppHostCapabilities([ops])
        #expect(router.handles("agent_tree.list"))
        #expect(!router.handles("agent.list"))
        #expect(!router.handles("chief.list"))
    }
}
