import CmuxNextAgentIntegrations
@testable import CmuxNextOnboarding
import CmuxNextPages
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// cmux's tools come with the app: `agents.cmuxMcp` is `on` unless the person turned it off in
/// Settings, and no launch, first-run window or Set Up cmux card asks about it.
@MainActor @Suite(.serialized) struct AgentToolsDefaultOnTests {
    // MARK: The report `cmux setup mcp` prints

    @Test func theSetupReportListsEveryAgentAndWhetherItGetsCmuxTools() throws {
        let report = """
        {"state": "ok", "clients": [
          {"id": "claude", "name": "Claude Code", "installed": true, "state": "terminals", "user_action": null},
          {"id": "codex", "name": "Codex", "installed": true, "state": "planned", "user_action": null},
          {"id": "gemini", "name": "Gemini", "installed": false, "state": "not_applicable"}
        ]}
        """
        let agents = try #require(AgentToolsAgent.agents(setupReport: Data(report.utf8)))
        #expect(agents == [AgentToolsAgent(id: "claude", name: "Claude Code", state: .terminals),
                           AgentToolsAgent(id: "codex", name: "Codex", state: .ready),
                           AgentToolsAgent(id: "gemini", name: "Gemini", state: .notInstalled, installed: false)])
        let failed = #"{"clients": [{"id": "claude", "name": "Claude Code", "installed": true, "state": "failed"}]}"#
        #expect(AgentToolsAgent.agents(setupReport: Data(failed.utf8))?.map(\.state) == [.failed])
        #expect(AgentToolsAgent.agents(setupReport: Data("not json".utf8)) == nil)
    }

    // MARK: The setting

    @Test func theChoiceIsOnUnlessThePersonTurnedItOff() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: AgentToolsChoice.path))
        #expect(descriptor.id == "agents.cmuxMcp")
        guard case .choice(let choices) = descriptor.kind else {
            Issue.record("agents.cmuxMcp is a choice")
            return
        }
        #expect(choices.map(\.value) == ["on", "off"])
        #expect(choices.map(\.value) == AgentToolsChoice.allCases.map(\.rawValue))
        #expect(descriptor.defaultValue == .string("on"), "cmux's tools come with the app")
        #expect(descriptor.isPaletteExposed)
        #expect(SettingsSchema.agentRefusedKeys["agents.cmuxMcp"] == .userOnly, "an agent must not change cmux's tools for itself")
        // No value, an old `ask` or any other value is the default; only `off` is off (cmux-tui's AgentsCmuxMcp too).
        for value in [nil, "on", "ask", "maybe", ""] { #expect(AgentToolsChoice(settingsValue: value) == .on, "\(value ?? "nil")") }
        #expect(AgentToolsChoice(settingsValue: "off") == .off)
    }

    // MARK: Nothing asks

    /// A default launch runs no first-run steps; capture builds and `--skip-onboarding` skip onboarding;
    /// `--onboarding` runs the first-run steps. No step asks about cmux's tools.
    @Test func noLaunchAsksAboutCmuxTools() {
        typealias Steps = OnboardingWindowPresenter.LaunchSteps
        #expect(!OnboardingModel.Step.allCases.map(\.rawValue).contains("agentTools"))
        #expect(Steps(environment: [:], arguments: ["/Applications/cmux NIGHTLY.app/Contents/MacOS/cmux"]) == .standard)
        #expect(Steps(environment: [:], arguments: ["cmux"]).skipsFirstRun, "first-run onboarding stays off")
        for (environment, arguments, showcase) in [(["CMUX_NEXT_SKIP_ONBOARDING": "1"], ["cmux"], false),
                                                   ([:], ["cmux", "--skip-onboarding"], false),
                                                   ([:], ["cmux"], true)] {
            #expect(Steps(environment: environment, arguments: arguments, showcase: showcase) == .none, "\(environment) \(arguments) showcase \(showcase)")
        }
        for (environment, arguments) in [(["CMUX_NEXT_ONBOARDING": "1"], ["cmux"]), ([:], ["cmux", "--onboarding"])] {
            #expect(Steps(environment: environment, arguments: arguments) == .firstRun, "\(environment) \(arguments)")
            #expect(!Steps(environment: environment, arguments: arguments).skipsFirstRun)
        }
    }

    /// The Set Up cmux card has no cmux Tools row, and its tools actions are unknown.
    @Test func theSetUpCardHasNoCmuxToolsRow() async throws {
        let suite = "cmux-agent-tools-card-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let environment = SetupCardEnvironment(account: { (false, nil) }, signInAccount: {}, cliState: { "missing" }, installCLI: { _ in },
                                               openAgents: {}, screenReader: { false })
        let provider = SetupCardPageProvider(setup: FirstRunSetup(defaults: defaults), agents: nil, environment: environment)
        defer { provider.stop() }
        #expect(provider.state["tools"] == nil)
        let click = PageCallContext(page: PageDescriptor.setupCard.id, userGesture: true, gestureEvent: 1)
        await #expect(throws: (any Error).self) {
            _ = try await provider.call("cmux.setup.run", params: ["action": ["kind": "addTools"]], context: click)
        }
    }
}
