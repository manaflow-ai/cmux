import CmuxNextCloud
import Foundation
import Testing
@testable import CmuxNextAgentPane

@Suite
@MainActor
struct AgentPaneCloudSignInTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func code(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["code"] as? String }

    @Test func agentPageOpsIncludeAllRestoredCloudV2Methods() {
        let ops = Set(AgentPageOps.all)
        for method in [
            "cloud.folderEnv.read",
            "cloud.repo.local", "cloud.repo.sync", "cloud.repo.list", "cloud.repo.add", "cloud.repo.attached", "cloud.repo.wait_github",
            "cloud.signIn", "cloud.signInCancel", "cloud.setUp", "cloud.setup.state", "cloud.connect",
        ] {
            #expect(ops.contains(AgentPageOps.namespace + method), "missing op \(method)")
        }
    }

    @Test func signInRequiresGestureAndSkipsBrowserWhenAlreadySignedIn() async {
        let model = AgentPaneModel(host: NoHost(), sessionId: nil)
        var browserCalls = 0
        model.onCloudSignedIn = { true }
        model.onCloudSignIn = { browserCalls += 1; return true }
        let key = UUID().uuidString
        let request = AgentPaneRequest(body: ["method": "cloud.signIn", "params": ["key": key]])
        #expect(Self.code(await model.respond(to: request)) == "transport.gesture_required")
        model.transport.gestures.record()
        let reply = await model.respond(to: request)
        #expect(reply["ok"] as? Bool == true)
        #expect((reply["value"] as? [String: Any])?["signedIn"] as? Bool == true)
        #expect(browserCalls == 0)
    }

    @Test func setupReadsAndMutationsKeepTheirPlacementRules() {
        func request(_ method: String, _ params: [String: Any]) -> AgentPaneRequest {
            AgentPaneRequest(body: ["method": method, "params": params])
        }
        for method in ["cloud.setup.state", "cloud.connect", "cloud.setUp"] {
            #expect(request(method, ["family": "claude", "action": "setUpClaude", "environment": "bad/id"]) == .unsupported(method))
        }
        let invalidMachine: [String: Any] = ["machine": NSNull(), "family": "claude", "action": "setUpClaude"]
        #expect(request("cloud.setup.state", invalidMachine) == .cloudSetupState(machine: nil, environment: nil))
        for method in ["cloud.connect", "cloud.setUp"] {
            #expect(request(method, invalidMachine) == .unsupported(method))
        }
        let profile = ["family": "providers/example", "action": "setUpClaude", "machine": "mac", "environment": "dev"]
        #expect(request("cloud.connect", profile) == .unsupported("cloud.connect"))
        #expect(request("cloud.setUp", profile) == .cloudSetUp(key: nil, action: "setUpClaude", family: "providers/example",
                                                              machine: "mac", environment: "dev"))
        #expect(request("cloud.setUp", profile.merging(["key": "invalid"]) { $1 }) == .unsupported("cloud.setUp"))
    }

    @Test func setUpWaitsForConnectionAndConnectOpensSettings() async {
        let model = AgentPaneModel(host: NoHost(), sessionId: nil)
        var ran: [(CloudSetup.Action, String)] = []
        var opened: [(String, String?, Bool)] = []
        let setup = CloudSetup(
            read: { .init(personal: [.init(id: "claude-token", families: ["claude"])], organization: []) },
            run: { action, family, _ in ran.append((action, family)) }
        )
        setup.openConnectionSettings = { family, machine, fromSend, _, _ in
            opened.append((family, machine, fromSend))
        }
        model.useCloudSetup(setup)

        // cloud.setup.state returns families and reasons without requiring a gesture.
        let stateReply = await model.respond(to: AgentPaneRequest(body: ["method": "cloud.setup.state", "params": [:]]))
        #expect(stateReply["ok"] as? Bool == true)
        let stateValue = stateReply["value"] as? [String: Any]
        let families = stateValue?["families"] as? [String: Bool]
        #expect(families?["claude"] == true)
        #expect(families?["codex"] == false)

        // cloud.setUp requires a gesture and succeeds once served.
        let setUp = AgentPaneRequest(body: ["method": "cloud.setUp", "params": ["action": "setUpClaude", "family": "claude"]])
        #expect(Self.code(await model.respond(to: setUp)) == "transport.gesture_required")
        model.transport.gestures.record()
        let setUpReply = await model.respond(to: setUp)
        #expect(setUpReply["ok"] as? Bool == true)
        #expect(ran.map(\.0) == [.setUpClaude] && ran.map(\.1) == ["claude"])

        // cloud.connect requires a gesture and routes to openConnectionSettings.
        let connect = AgentPaneRequest(body: ["method": "cloud.connect", "params": ["family": "codex"]])
        #expect(Self.code(await model.respond(to: connect)) == "transport.gesture_required")
        model.transport.gestures.record()
        let connectReply = await model.respond(to: connect)
        #expect(connectReply["ok"] as? Bool == true)
        #expect(opened.count == 1 && opened[0].0 == "codex" && opened[0].2 == false)
    }

    @Test func signInFailedEndsWaitingSetUpWithCode() async {
        let model = AgentPaneModel(host: NoHost(), sessionId: nil)
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.connectInPlace = { [weak setup] _ in
            Task { @MainActor in setup?.signInFailed("access_denied", family: "claude") }
            return true
        }
        model.useCloudSetup(setup)
        model.transport.gestures.record()
        let key = UUID().uuidString
        let reply = await model.respond(to: AgentPaneRequest(body: [
            "method": "cloud.setUp",
            "params": ["key": key, "action": "setUpClaude", "family": "claude"],
        ]))
        #expect(Self.code(reply) == "cloud_setup_failed")
        // AgentPaneReply.failure carries its text as `userMessage`, which cloudSignIn.ts reads first.
        #expect((reply["error"] as? [String: Any])?["userMessage"] as? String == "access_denied")
    }
}
