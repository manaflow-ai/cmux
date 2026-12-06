import Foundation
import Testing
@testable import CmuxNextAgentPane

/// `cloudMachine.mcpServers`: the composer's Cloud options list the account's connected MCP servers
/// (``AgentPaneCloudMcpServers``) from `cmux mcp-servers catalog --json`, never a key.
@MainActor
struct AgentPaneCloudMcpServersTests {
    /// One line, as the CLI prints it (`println!` of the answer, cmux-tui `cli/mcp_servers.rs`): `fromCatalog` reads
    /// the output's last line, so the entries written over several lines here are joined.
    private static let catalog = """
    {"ok":true,"available":true,"connected":2,"entries":[
     {"name":"linear","title":"Linear","state":"connected","connectionId":"mcps_a1","owner":"me","toolCount":12},
     {"name":"notion","title":"Notion","state":"connect","connectionId":null},
     {"name":"wiki","title":"","state":"connected","connectionId":"mcps_b2","owner":"team"},
     {"name":"vercel","title":"Vercel","state":"reconnect","connectionId":"mcps_c3"}]}
    """.replacingOccurrences(of: "\n", with: "")

    @Test func decodesOnlyWithEmptyParams() {
        #expect(AgentPaneRequest(body: ["method": "cloudMachine.mcpServers"]) == .cloudMachine(.mcpServers))
        #expect(AgentPaneRequest(body: ["method": "cloudMachine.mcpServers", "params": ["team": "x"]])
            == .unsupported("cloudMachine.mcpServers"))
    }

    @Test func listsTheConnectedServersOfTheCatalog() {
        let listed = AgentPaneCloudMcpServers.fromCatalog(Data(Self.catalog.utf8))
        #expect(listed.available)
        #expect(listed.servers == [
            .init(id: "mcps_a1", name: "linear", title: "Linear", owner: "me", tools: 12),
            .init(id: "mcps_b2", name: "wiki", title: "wiki", owner: "team"),
        ])
    }

    @Test func aRefusalOrNoiseListsNone() {
        let refused = AgentPaneCloudMcpServers.fromCatalog(Data(#"{"ok":false,"error":{"code":"auth.no_token","message":"x"}}"#.utf8))
        #expect(refused == .init(available: false, servers: []))
        #expect(AgentPaneCloudMcpServers.fromCatalog(Data("not json".utf8)) == .init(available: false, servers: []))
    }

    @Test func theReplyNamesTheBuiltinAndIsJSON() async throws {
        let machines = AgentPaneCloudMachines()
        let gestures = AgentPaneUserGestures()
        // Unset (no App): refused.
        #expect(await AgentPaneCloudMachineRequest.mcpServers.reply(machines, gestures: gestures)["ok"] as? Bool != true)
        machines.mcpServers = { AgentPaneCloudMcpServers.fromCatalog(Data(Self.catalog.utf8)) }
        let reply = await AgentPaneCloudMachineRequest.mcpServers.reply(machines, gestures: gestures)
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["builtin"] as? String == "cmux-hosted")
        #expect((value["servers"] as? [[String: Any]])?.count == 2)
        #expect(JSONSerialization.isValidJSONObject(reply))
    }
}
