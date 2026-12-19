import CmuxNextApps
import Testing

/// `agent_tree.list` is a scoped, read-only projection for custom panes.
@MainActor
struct AgentTreeAppOpsTests {
    private static let snapshot = AgentTreeSnapshot(
        chief: AgentTreeChief(id: "chief:home-1", participant: "agent-chief-1", state: "working"),
        nodes: [
            AgentTreeNode(id: "turn-1", kind: "turn", parentID: "chief:home-1", parentKey: "optchat-chief:home-1", state: "working", harness: "claude"),
            AgentTreeNode(id: "sub-1", kind: "subagent", parentID: "chief:home-1", parentKey: "optchat-chief:home-1", state: "input", harness: "codex"),
            AgentTreeNode(id: "compact-1", kind: "compactor", parentID: "chief:home-1", parentKey: "optchat-chief:home-1", state: "idle", harness: "claude"),
            AgentTreeNode(id: "agent-1", kind: "agent", parentID: "sub-1", parentKey: "sub-1", state: "idle", harness: nil),
        ],
        compaction: AgentTreeCompaction(slots: [
            AgentTreeNode(id: "compact-1", kind: "compactor", parentID: "chief:home-1", parentKey: "optchat-chief:home-1", state: "idle", harness: "claude"),
        ])
    )

    private func request(_ params: AppJSON = [:], op: String = "agent_tree.list") -> AppHostCapabilityRequest {
        AppHostCapabilityRequest(app: "local/agent-map", op: op, params: params, origin: "script")
    }

    @Test func listReturnsChiefLinksAndActiveCompactionSlots() async throws {
        let ops = AgentTreeAppOps { Self.snapshot }
        #expect(ops.families == ["agent_tree"])
        let value = try await ops.handle(request())
        #expect(value["chief"] == ["id": "chief:home-1", "participant": "agent-chief-1", "state": "working"])
        let nodes = try #require(value["nodes"]?.arrayValue)
        #expect(nodes.count == 4)
        #expect(nodes[1]["parent_id"] == "chief:home-1")
        #expect(nodes[1]["kind"] == "subagent")
        #expect(nodes[3]["parent_id"] == "sub-1")
        #expect(nodes[1]["title"] == nil, "task text is not part of the tree projection")
        #expect(nodes[1]["cwd"] == nil, "paths are not part of the tree projection")
        let compaction = try #require(value["compaction"]?.objectValue)
        #expect(compaction["active"] == 1)
        #expect(compaction["slots"]?.arrayValue?.first?["kind"] == "compactor")
    }

    @Test func noParamsIsTheSameAsEmptyParams() async throws {
        let ops = AgentTreeAppOps { Self.snapshot }
        #expect(try await ops.handle(request(.null)) == ops.handle(request([:])))
    }

    @Test func unknownParamsAndOtherOpsAreRefused() async {
        let ops = AgentTreeAppOps { Self.snapshot }
        await #expect(throws: AppHostCapabilityError.self) { try await ops.handle(request(["limit": 3])) }
        do {
            _ = try await ops.handle(request(op: "agent_tree.write"))
            Issue.record("expected a refusal")
        } catch {
            #expect(error.code == "operation.unsupported")
        }
    }

    @Test func routerKeepsTheTreeFamilySeparateFromDaemonAgentList() {
        let router = AppHostCapabilities([AgentTreeAppOps { Self.snapshot }])
        #expect(router.handles("agent_tree.list"))
        #expect(!router.handles("agent.list"))
    }
}
