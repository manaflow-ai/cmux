import CmuxNextCloud
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The composer's Cloud options on a `cloud.startChat` (size, snapshot, environment variables, MCP servers): decoded
/// whole or the start is refused, the size a floor the plan caps, a snapshot's machine in place of a size or environment.
@Suite
struct AgentPaneCloudStartOptionsTests {
    private static func params(_ extra: [String: Any]) -> [String: Any] {
        var params: [String: Any] = ["task": "go", "key": UUID().uuidString]
        params.merge(extra) { $1 }
        return params
    }

    @Test func sizeSnapshotVariablesAndServersAreDecoded() throws {
        let start = try #require(AgentPaneCloudStart(params: Self.params([
            "size": "lg", "planMax": "xl",
            "envVars": [["name": "API_URL", "secretRef": "folder:.env#API_URL", "scope": "folder"],
                        ["name": "NPM_URL", "value": "https://npm.test", "secretRef": "env:env_1", "scope": "dependency"]],
            "mcpServers": ["mcp_github", "mcp_github", "mcp_linear"],
        ])))
        #expect(start.requestedSize == .lg)
        #expect(start.size == .lg)
        #expect(start.envVars == [.init(name: "API_URL", secretRef: "folder:.env#API_URL", scope: .folder),
                                  .init(name: "NPM_URL", value: "https://npm.test", secretRef: "env:env_1", scope: .dependency)])
        #expect(start.envVars.compactMap(\.delivery) == [
            AgentPaneCloudEnvVar(name: "API_URL", source: .folder(file: ".env")),
            AgentPaneCloudEnvVar(name: "NPM_URL", source: .dependency(environment: "env_1", value: "https://npm.test")),
        ])
        #expect(start.mcpServers == ["mcp_github", "mcp_linear"])
        #expect(start.hasCloudOptions)
        #expect(!start.allowsHybridStart) // picked Cloud options never start here first
        #expect(start.requestedSizeRefusal == nil)
        #expect(start.envVars[1].planEntry["secret_ref"] as? String == "env:env_1")
        #expect(start.envVars[1].planEntry["value"] == nil)
        #expect(start.seed(cwd: "/w").hostedMcpServers == ["mcp_github", "mcp_linear"]) // the chat's agent gets the pick
    }

    /// No MCP pick keeps every hosted server; an empty pick is "none", carried to the chat's start as empty.
    @Test func anEmptyMcpPickIsNoneAndNoPickIsEvery() throws {
        let unset = try #require(AgentPaneCloudStart(params: Self.params([:])))
        #expect(unset.mcpServers == nil)
        #expect(!unset.hasCloudOptions)
        #expect(unset.seed(cwd: "/w").hostedMcpServers == nil)
        let none = try #require(AgentPaneCloudStart(params: Self.params(["mcpServers": [String]()])))
        #expect(none.mcpServers == [])
        #expect(none.hasCloudOptions)
        #expect(none.seed(cwd: "/w").hostedMcpServers == [])
    }

    /// `cloud.spare.warm` decodes an optional ladder size (`sm`..`2xl`) and refuses unknown sizes or extra keys.
    @Test func spareWarmRequestDecodesOptionalSize() {
        #expect(AgentPaneCloudSpareWarmRequest(method: "cloud.spare.warm", params: nil)?.size == nil)
        #expect(AgentPaneCloudSpareWarmRequest(method: "cloud.spare.warm", params: [:])?.size == nil)
        #expect(AgentPaneCloudSpareWarmRequest(method: "cloud.spare.warm", params: ["size": "lg"])?.size == .lg)
        #expect(AgentPaneCloudSpareWarmRequest(method: "cloud.spare.warm", params: ["size": "2xl"])?.size == .xxl)
        #expect(AgentPaneCloudSpareWarmRequest(method: "cloud.spare.warm", params: ["size": "huge"]) == nil)
        #expect(AgentPaneCloudSpareWarmRequest(method: "cloud.spare.warm", params: ["size": "sm", "extra": 1]) == nil)
        let warm = AgentPaneRequest(body: ["method": "cloud.spare.warm", "params": ["size": "md"]])
        #expect(warm == .cloudSpareWarm(.init(size: .md)))
    }

    @Test func malformedOptionsRefuseTheStart() {
        let bad: [[String: Any]] = [
            ["size": "huge"],
            ["size": 4],
            ["snapshot": "snap 1"],
            ["envVars": [["name": "1BAD", "secretRef": "folder:.env#1BAD", "scope": "folder"]]],
            // A folder entry never carries a value from the page, and names a folder file and its own name.
            ["envVars": [["name": "A", "value": "x", "secretRef": "folder:.env#A", "scope": "folder"]]],
            ["envVars": [["name": "A", "value": "x", "scope": "folder"]]],
            ["envVars": [["name": "A", "secretRef": "folder:../x#A", "scope": "folder"]]],
            ["envVars": [["name": "A", "scope": "folder"]]],
            ["envVars": [["name": "A", "secretRef": "env:e1", "scope": "dependency"]]],
            ["envVars": [["name": "A", "value": "a\nb", "scope": "dependency"]]],
            ["envVars": [["name": "A", "value": "x", "scope": "machine"]]],
            ["envVars": [["name": "A", "value": "x", "scope": "dependency"], ["name": "A", "value": "y", "scope": "dependency"]]],
            ["envVars": [["name": "A", "value": "x", "scope": "dependency", "extra": 1] as [String: Any]]],
            ["mcpServers": ["has space"]],
            ["mcpServers": "mcp_github"],
        ]
        for extra in bad {
            #expect(AgentPaneCloudStart(params: Self.params(extra)) == nil, "\(extra)")
        }
        // The same name in the other scope is its own variable.
        #expect(AgentPaneCloudStart(params: Self.params(["envVars": [["name": "A", "secretRef": "folder:.env#A", "scope": "folder"],
                                                                      ["name": "A", "value": "y", "scope": "dependency"]]])) != nil)
    }

    @Test func aSizePastThePlanIsItsUpgradeCard() throws {
        let start = try #require(AgentPaneCloudStart(params: Self.params(["size": "2xl", "planMax": "lg"])))
        let locked = try #require(start.requestedSizeRefusal)
        #expect(locked.needed == .xxl)
        #expect(locked.allowed == .lg)
        // Plan not known: the server's own refusal answers.
        #expect(try #require(AgentPaneCloudStart(params: Self.params(["size": "2xl"]))).requestedSizeRefusal == nil)
    }

    @Test func theRequestedSizeIsAFloorForTheFolder() throws {
        let start = try #require(AgentPaneCloudStart(params: Self.params(["size": "md"])))
        #expect(start.atLeastRequested(.sm) == .md)
        #expect(start.atLeastRequested(.lg) == .lg)
        #expect(start.atLeastRequested(nil) == .md)
        let none = try #require(AgentPaneCloudStart(params: Self.params([:])))
        #expect(none.atLeastRequested(.sm) == .sm)
        #expect(none.atLeastRequested(nil) == nil)
        #expect(!none.hasCloudOptions)
    }

    @Test func aSnapshotReplacesEnvironmentWhileKeepingSize() throws {
        let start = try #require(AgentPaneCloudStart(params: Self.params(["snapshot": "snap_1", "size": "lg", "environment": "env_1"])))
        #expect(start.snapshot == "snap_1")
        #expect(start.requestedSize == .lg)
        #expect(start.size == .lg)
        #expect(start.environment == nil)
    }

    @Test func snapshotListRequestIsDecoded() {
        let team = AgentPaneRequest(body: ["method": "cloud.snapshot.list", "params": [:] as [String: Any]])
        guard case .cloudSnapshotList(let all) = team else { Issue.record("\(team)"); return }
        #expect(all.machine == nil)
        #expect(all.team == nil)
        let one = AgentPaneRequest(body: ["method": "cloud.snapshot.list", "params": ["machine": "vm_1", "team": "team_acme"]])
        guard case .cloudSnapshotList(let request) = one else { Issue.record("\(one)"); return }
        #expect(request.machine == "vm_1")
        #expect(request.team == "team_acme")
        let bad = AgentPaneRequest(body: ["method": "cloud.snapshot.list", "params": ["other": 1]])
        guard case .unsupported = bad else { Issue.record("\(bad)"); return }
        let badTeam = AgentPaneRequest(body: ["method": "cloud.snapshot.list", "params": ["team": "not valid team"]])
        guard case .unsupported = badTeam else { Issue.record("\(badTeam)"); return }
    }
}
