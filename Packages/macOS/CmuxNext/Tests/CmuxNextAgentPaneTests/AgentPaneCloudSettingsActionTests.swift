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

    @Test func setUpMoreForCloudOpensSettingsCloud() async {
        let model = AgentPaneModel(host: NoHost())
        var ran: [String] = []
        var arguments: [[String: String]] = []
        model.onRunAction = { id, args in ran.append(id); arguments.append(args); return .ran }
        let request = AgentPaneRequest(body: ["method": "action.run", "params": ["id": "openSettings"]])
        #expect(await model.respond(to: request)["ok"] as? Bool == true)
        #expect(ran == ["openSettings"])
        #expect(arguments == [["route": "#/settings/cloud"]])
    }

    @Test func cloudOptionsOpensANamedSettingsPageAndNothingElse() async {
        let model = AgentPaneModel(host: NoHost())
        var arguments: [[String: String]] = []
        model.onRunAction = { _, args in arguments.append(args); return .ran }
        for section in ["projects", "connections", "machineSize", "cloud", "unknown"] {
            model.transport.gestures.record()
            let request = AgentPaneRequest(body: ["method": "action.run", "params": ["id": "openSettings", "section": section]])
            #expect(await model.respond(to: request)["ok"] as? Bool == true)
        }
        #expect(arguments.map { $0["route"] } == [
            "#/settings/projects", "#/settings/integrations", "#/settings/machines?focus=cloud.defaultMachineSize",
            "#/settings/cloud", "#/settings/cloud",
        ])
    }

    /// Projects & Setup opens on the chat's environment and team when they are valid route tokens.
    @Test func projectsOpensOnTheNamedEnvironmentAndTeam() async {
        let model = AgentPaneModel(host: NoHost())
        var routes: [String?] = []
        model.onRunAction = { _, args in routes.append(args["route"]); return .ran }
        for params in [
            ["id": "openSettings", "section": "projects", "environment": "env_01JABC-x", "team": "team-12"],
            ["id": "openSettings", "section": "projects", "team": "team-12"],
        ] {
            model.transport.gestures.record()
            let request = AgentPaneRequest(body: ["method": "action.run", "params": params])
            #expect(await model.respond(to: request)["ok"] as? Bool == true)
        }
        #expect(routes == [
            "#/settings/projects?focus=env_01JABC-x&team=team-12", "#/settings/projects?team=team-12",
        ])
    }

    @Test func rejectsAnUntrustedSettingsRoute() async {
        let model = AgentPaneModel(host: NoHost())
        var ran = false
        model.onRunAction = { _, _ in ran = true; return .ran }
        for params in [
            ["id": "openSettings", "section": "#/settings/developer"],
            ["id": "openSettings", "section": "projects", "team": "team&focus=x"],
        ] {
            model.transport.gestures.record()
            let request = AgentPaneRequest(body: ["method": "action.run", "params": params])
            #expect(await model.respond(to: request)["ok"] as? Bool == false)
        }
        #expect(!ran)
    }
}
