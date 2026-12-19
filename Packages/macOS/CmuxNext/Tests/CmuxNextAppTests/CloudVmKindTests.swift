@testable import CmuxNextApp
import CmuxNextCloud
@testable import CmuxNextDaemon
import Foundation
import Testing

/// The link's owner answer (the Cloud API's answer, for the signed-in caller, whether a machine is
/// its own personal VM) decides a start's `vm_kind: "owner"`, and with it the VM boundary for that
/// machine's remote chains (acpmux `hub/vm_boundary.rs`).
struct CloudVmKindTests {
    @Test func onlyTheOwnersCapableMachineReceivesAnEndpoint() {
        let endpoint = AgentSessionAttachClient.LaunchEndpoint(kind: .openAI, baseUrl: "https://provider.example", models: ["small"])
        let params = { (owns: Bool, supports: Bool) in
            AgentSessionAttachClient.startParams(cwd: nil, harness: "opencode", homeConfirmed: false, personKey: nil,
                servesKeyedReason: false, callerOwnsVM: owns, servesVMKind: true, model: "byo/small", servesModel: true,
                servesCredentials: true, credentials: ["CMUX_BYO_API_KEY": "fixture-secret"],
                servesEndpointCredentials: supports, launchEndpoint: endpoint)
        }
        #expect(params(true, false)["credentials"] == nil)
        #expect(params(false, true)["credentials"] == nil)
        let wire = params(true, true)["credentials"] as? [String: any Sendable]
        #expect((wire?["endpoint"] as? [String: any Sendable])?["models"] as? [String] == ["small"])
    }

    /// `agent-session-start` sends `vm_kind: "owner"` only on the caller's owner answer and only
    /// to a daemon that takes the param (an older one refuses an unknown param).
    @Test func aStartSendsTheOwnerWordOnlyToADaemonThatTakesIt() {
        let params = { (owns: Bool, serves: Bool) in
            AgentSessionAttachClient.startParams(cwd: "/w", harness: nil, homeConfirmed: false, personKey: nil,
                                                 servesKeyedReason: false, callerOwnsVM: owns, servesVMKind: serves)
        }
        #expect(params(true, true)["vm_kind"] as? String == "owner")
        #expect(params(true, false)["vm_kind"] == nil)
        #expect(params(false, true)["vm_kind"] == nil)
        #expect(params(false, false)["vm_kind"] == nil)
        #expect(DaemonCapability.agentSessionStartVMKind.rawValue == "agent-session-start-vm-kind-v1")
    }

    @Test func aStartSendsTheModelOnlyToARecentDaemon() {
        let old = AgentSessionAttachClient.startParams(cwd: "/w", harness: "codex",
                                                       homeConfirmed: false, personKey: nil,
                                                       servesKeyedReason: false, callerOwnsVM: false,
                                                       servesVMKind: false, model: "m", servesModel: false)
        let recent = AgentSessionAttachClient.startParams(cwd: "/w", harness: "codex",
                                                          homeConfirmed: false, personKey: nil,
                                                          servesKeyedReason: false, callerOwnsVM: false,
                                                          servesVMKind: false, model: "m", servesModel: true)
        #expect(old["model"] == nil)
        #expect(recent["model"] as? String == "m")
        #expect(DaemonCapability.agentSessionStartModel.rawValue == "agent-session-start-model-v1")
    }

    /// A Cloud chat on the person's own machine starts in their `agents.defaultPermissionMode`, as a local new chat does
    /// (unset: full access, acpmux's default), sent only to a daemon that takes it and only for the owner's own VM; a value
    /// acpmux does not know sends nothing, so the start keeps asking.
    @Test func anOwnersStartSendsThePersonsPermissionMode() {
        let params = { (setting: String?, owns: Bool, serves: Bool) in
            AgentSessionAttachClient.startParams(cwd: nil, harness: nil, homeConfirmed: false, personKey: nil, servesKeyedReason: false,
                                                 callerOwnsVM: owns, servesVMKind: true, servesPermissionMode: serves,
                                                 permissionMode: setting)["permission_mode"] as? String
        }
        #expect(params(nil, true, true) == "fullAccess")
        #expect(params("bypassPermissions", true, true) == "fullAccess")
        #expect(params("standard", true, true) == "standard")
        #expect(params("ask", true, true) == "ask")
        #expect(params("anything", true, true) == nil)
        #expect(params("fullAccess", false, true) == nil, "a teammate's or another host's start keeps asking")
        #expect(params("fullAccess", true, false) == nil, "an older daemon refuses an unknown param")
        #expect(DaemonCapability.agentSessionStartPermissionMode.rawValue == "agent-session-start-permission-mode-v1")
    }

    /// SSH peers take an explicit mode only with both the keyed daemon run and this Mac's
    /// separately authenticated per-machine grant. Key enrollment by itself keeps the asking
    /// default, even when the page picked Bypass permissions.
    @Test func aKeyedPeerSendsItsModeOnlyAfterTheFullAccessGrant() {
        let ungranted = AgentSessionAttachClient.startParams(
            cwd: "/work", harness: "claude", homeConfirmed: false,
            personKey: .init(instance: "run-a", fullAccess: false),
            servesKeyedReason: true, callerOwnsVM: false, servesVMKind: false,
            servesPermissionMode: true, permissionMode: nil,
            startMode: "bypassPermissions", servesStartMode: true)
        #expect(ungranted["require_person_key"] as? Bool == true)
        #expect(ungranted["permission_mode"] == nil)
        #expect(ungranted["mode"] == nil)

        let granted = AgentSessionAttachClient.startParams(
            cwd: "/work", harness: "claude", homeConfirmed: false,
            personKey: .init(instance: "run-a", fullAccess: true),
            servesKeyedReason: true, callerOwnsVM: false, servesVMKind: false,
            servesPermissionMode: true, permissionMode: nil,
            startMode: "bypassPermissions", servesStartMode: true)
        #expect(granted["require_person_key"] as? Bool == true)
        #expect(granted["person_instance"] as? String == "run-a")
        #expect(granted["permission_mode"] as? String == "fullAccess")
        #expect(granted["mode"] as? String == "bypassPermissions")
    }

    /// The person's mode pick goes only with the owner word, and only to a daemon that takes it: a
    /// teammate's or a team machine's start never names a mode (the daemon would ignore it anyway).
    @Test func aStartSendsTheModePickOnlyWithTheOwnerWord() {
        let params = { (owns: Bool, servesKind: Bool, servesMode: Bool) in
            AgentSessionAttachClient.startParams(cwd: "/w", harness: "claude", homeConfirmed: false, personKey: nil,
                                                 servesKeyedReason: false, callerOwnsVM: owns, servesVMKind: servesKind,
                                                 startMode: "bypassPermissions", servesStartMode: servesMode)
        }
        #expect(params(true, true, true)["mode"] as? String == "bypassPermissions")
        #expect(params(true, true, false)["mode"] == nil)
        #expect(params(true, false, true)["mode"] == nil)
        #expect(params(false, true, true)["mode"] == nil)
        #expect(DaemonCapability.agentSessionStartMode.rawValue == "agent-session-start-mode-v1")
    }

    @Test func aNoFolderStartOmitsCwdOnlyAsAnAbsentParameter() {
        let params = AgentSessionAttachClient.startParams(cwd: nil, harness: nil, homeConfirmed: false, personKey: nil,
                                                           servesKeyedReason: false, callerOwnsVM: true, servesVMKind: true)
        #expect(params["cwd"] == nil)
        #expect(params["vm_kind"] as? String == "owner")
        #expect(DaemonCapability.agentSessionStartNoCwd.rawValue == "agent-session-start-no-cwd-v1")
    }

    /// The chat's hosted MCP pick goes only with the owner word, only to a daemon that takes it, and an empty pick
    /// (none) is sent as empty, never dropped into "every server".
    @Test func aStartSendsTheHostedMcpPickOnlyWithTheOwnerWord() {
        let params = { (owns: Bool, servesKind: Bool, serves: Bool, servers: [String]?) in
            AgentSessionAttachClient.startParams(cwd: "/w", harness: "claude", homeConfirmed: false, personKey: nil,
                                                 servesKeyedReason: false, callerOwnsVM: owns, servesVMKind: servesKind,
                                                 servesHostedMcp: serves, hostedMcpServers: servers)
        }
        #expect(params(true, true, true, ["cmux-hosted", "mcps_1"])["hosted_mcp_servers"] as? [String] == ["cmux-hosted", "mcps_1"])
        #expect(params(true, true, true, [])["hosted_mcp_servers"] as? [String] == [])
        #expect(params(true, true, true, nil)["hosted_mcp_servers"] == nil)
        #expect(params(true, true, false, ["mcps_1"])["hosted_mcp_servers"] == nil)
        #expect(params(true, false, true, ["mcps_1"])["hosted_mcp_servers"] == nil)
        #expect(params(false, true, true, ["mcps_1"])["hosted_mcp_servers"] == nil)
        #expect(AgentSessionAttachClient.startHostedMcpCapability == "agent-session-start-hosted-mcp-v1")
    }
}
