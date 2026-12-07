import CmuxNextAccounts
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCloud
@testable import CmuxNextDaemon
import Foundation
import Testing

/// The App's part of the composer's Cloud options: variables and MCP servers go to cmux-tui's plan as is, a snapshot
/// restore is keyed by its send, and `cloud.snapshot.list` offers only ready snapshots, newest first.
@Suite
@MainActor
struct CloudStartChatOptionsTests {
    @Test func planRequestCarriesVariablesAndServersOnlyWhenPicked() throws {
        let start = try #require(AgentPaneCloudStart(params: [
            "task": "go", "key": UUID().uuidString, "size": "md",
            // A dependency variable carries its plain value (with its environment's reference when known).
            "envVars": [["name": "NPM_TOKEN", "value": "npm-token-value", "secretRef": "npm", "scope": "dependency"]],
            "mcpServers": ["mcp_github"],
        ]))
        let json = CloudStartChat.planRequest(key: start.key, account: ["user-leo", nil], workspace: nil, user: nil, machines: [], stored: [],
                                              readiness: (.fallback, []), size: start.size, envVars: start.envVars, mcpServers: start.mcpServers)
        let request = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(request["size"] as? String == "md")
        #expect(request["mcp_servers"] as? [String] == ["mcp_github"])
        let vars = try #require(request["env_vars"] as? [[String: Any]])
        #expect(vars.count == 1)
        #expect(vars.first?["name"] as? String == "NPM_TOKEN")
        #expect(vars.first?["secret_ref"] as? String == "npm")
        #expect(vars.first?["scope"] as? String == "dependency")

        let plain = CloudStartChat.planRequest(key: start.key, account: ["user-leo", nil], workspace: nil, user: nil, machines: [], stored: [],
                                               readiness: (.fallback, []))
        let none = try #require(JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any])
        #expect(none["env_vars"] == nil)
        #expect(none["mcp_servers"] == nil)
    }

    /// "No MCP servers" (`[]`) reaches the plan as `[]`, never dropped into "not chosen" (every server).
    @Test func emptyServerListIsNoneNotUnset() throws {
        let none = try #require(AgentPaneCloudStart(params: ["task": "go", "key": UUID().uuidString, "mcpServers": [String]()]))
        #expect(none.mcpServers == [])
        #expect(none.hasCloudOptions)
        let unset = try #require(AgentPaneCloudStart(params: ["task": "go", "key": UUID().uuidString]))
        #expect(unset.mcpServers == nil)
        #expect(CloudStartOptions.planFields(envVars: [], mcpServers: [])["mcp_servers"] as? [String] == [])
        #expect(CloudStartOptions.planFields(envVars: [], mcpServers: nil)["mcp_servers"] == nil)
    }

    @Test func snapshotRestoreIsKeyedBySend() {
        let key = UUID().uuidString
        #expect(CloudStartOptions.snapshotRestoreKey(key) == CloudStartOptions.snapshotRestoreKey(key))
        #expect(CloudStartOptions.snapshotRestoreKey(key) != CloudStartOptions.snapshotRestoreKey(UUID().uuidString))
    }

    @Test func snapshotRestoreForwardsPickedSizeAndPinsMachine() async throws {
        let start = try #require(AgentPaneCloudStart(params: [
            "task": "go", "key": UUID().uuidString, "snapshot": "snap_1", "size": "lg",
        ]))
        var captured: [String: JSONValue] = [:]
        var refreshed = false
        let restored = try await CloudStartOptions.restored(start, restore: { args, _ in
            captured = args
            return "vm_restored"
        }, refresh: { refreshed = true })
        #expect(captured["snapshot"] == .string("snap_1"))
        #expect(captured["size"] == .string("lg"))
        #expect(refreshed)
        #expect(restored.machine == "vm_restored")
        #expect(restored.snapshot == nil)
    }

    @Test func snapshotListRoutesToSelectedTeamWhenDifferentFromActive() async {
        actor Recorder {
            var usedAppOps = false
            var usedTeam: String?
            func markAppOps() { usedAppOps = true }
            func markTeam(_ team: String) { usedTeam = team }
        }
        let otherRecorder = Recorder()
        let other = await CloudStartOptions.listReply(
            AgentPaneCloudSnapshotRequest(team: "team_acme"),
            refusal: nil,
            activeTeam: "team_personal",
            appOps: { _, _, _, _ in await otherRecorder.markAppOps(); return .object(["snapshots": .array([])]) },
            teamOps: { team in
                return { _, _, _, _ in await otherRecorder.markTeam(team); return .object(["snapshots": .array([])]) }
            },
            failure: { _ in (nil, "err") }
        )
        #expect(other["ok"] as? Bool == true)
        #expect(await otherRecorder.usedTeam == "team_acme")
        #expect(await !otherRecorder.usedAppOps)

        let sameRecorder = Recorder()
        let same = await CloudStartOptions.listReply(
            AgentPaneCloudSnapshotRequest(team: "team_personal"),
            refusal: nil,
            activeTeam: "team_personal",
            appOps: { _, _, _, _ in await sameRecorder.markAppOps(); return .object(["snapshots": .array([])]) },
            teamOps: { team in
                return { _, _, _, _ in await sameRecorder.markTeam(team); return .object(["snapshots": .array([])]) }
            },
            failure: { _ in (nil, "err") }
        )
        #expect(same["ok"] as? Bool == true)
        #expect(await sameRecorder.usedTeam == nil)
        #expect(await sameRecorder.usedAppOps)
    }

    @Test func snapshotRowsAreReadyOnlyNewestFirst() {
        let answer: JSONValue = .object(["snapshots": .array([
            .object(["id": .string("snap_old"), "status": .string("ready"), "created_at": .number(1), "name": .string("old"), "machine": .string("vm_1")]),
            .object(["id": .string("snap_busy"), "status": .string("creating"), "created_at": .number(5), "name": .null, "machine": .string("vm_1")]),
            .object(["id": .string("snap_new"), "status": .string("ready"), "created_at": .number(9), "name": .null, "machine": .string("vm_2")]),
        ])])
        let rows = CloudStartOptions.snapshotRows(answer)
        #expect(rows.map { $0["id"] as? String } == ["snap_new", "snap_old"])
        #expect(rows.first?["createdAt"] as? Double == 9)
        #expect(rows.first?["name"] is NSNull)
        #expect(rows.last?["name"] as? String == "old")
        #expect(CloudStartOptions.snapshotRows(.object([:])).isEmpty)
    }
}
