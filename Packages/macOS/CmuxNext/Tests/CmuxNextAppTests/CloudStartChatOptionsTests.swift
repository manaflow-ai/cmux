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
            "envVars": [["name": "NPM_TOKEN", "secretRef": "npm", "scope": "dependency"]],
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
