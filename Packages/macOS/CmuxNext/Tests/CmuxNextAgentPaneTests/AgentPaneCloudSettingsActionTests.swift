import Testing
@testable import CmuxNextAgentPane

/// The model picker's "Set up more for Cloud…" row with Cloud picked (cmux#51731): Open Settings on Settings > Cloud,
/// on the person's gesture in the pane. The page may name only one of the app's Settings pages (`section`); the route
/// is always the app's.
@MainActor
struct AgentPaneCloudSettingsActionTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func setUpMoreForCloudOpensSettingsCloudOnAGesture() async {
        let model = AgentPaneModel(host: NoHost())
        var ran: [String] = []
        var arguments: [[String: String]] = []
        model.onRunAction = { id, args in ran.append(id); arguments.append(args); return .ran }
        #expect(await model.respond(to: .runAction("openSettings"))["ok"] as? Bool != true)
        #expect(ran.isEmpty, "no gesture, no Settings")
        model.transport.gestures.record()
        #expect(await model.respond(to: .runAction("openSettings"))["ok"] as? Bool == true)
        #expect(ran == ["openSettings"])
        #expect(arguments == [["route": "#/settings/cloud"]])
    }

    @Test func cloudOptionsOpensANamedSettingsPageAndNothingElse() async {
        let model = AgentPaneModel(host: NoHost())
        var arguments: [[String: String]] = []
        model.onRunAction = { _, args in arguments.append(args); return .ran }
        for section in ["projects", "connections", "machineSize", "cloud", "#/settings/developer", "../projects"] {
            model.transport.gestures.record()
            #expect(await model.respond(to: .runAction("openSettings", section: section))["ok"] as? Bool == true)
        }
        #expect(arguments.map { $0["route"] } == [
            "#/settings/projects", "#/settings/integrations", "#/settings/machines?focus=cloud.defaultMachineSize",
            "#/settings/cloud", "#/settings/cloud", "#/settings/cloud",
        ])
    }
}
