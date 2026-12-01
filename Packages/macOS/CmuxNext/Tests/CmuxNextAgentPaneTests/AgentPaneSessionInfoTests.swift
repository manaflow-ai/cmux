import CmuxNextActions
import CmuxNextPages
import CmuxNextSettings
import Testing
@testable import CmuxNextAgentPane

@Suite(.serialized)
@MainActor
struct AgentPaneSessionInfoTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    @Test func automationMustRequestFocusBeforeTogglingSessionInfo() {
        let registry = ActionRegistry.standard()
        registry.context = ActionContext(rawValue: .max)
        var toggles = 0
        #expect(registry.bindAgentPaneSessionInfo(isOn: { true }) { _ in toggles += 1 })
        let refusal = registry.capturingRefusal {
            registry.perform("agentPane.toggleSessionInfo", invocation: ActionInvocation(origin: .cli))
        }
        #expect(refusal == "Opening Session Info requires focus.")
        #expect(toggles == 0)
        registry.perform("agentPane.toggleSessionInfo", invocation: ActionInvocation(origin: .cli, focusRequested: true))
        #expect(toggles == 1)
    }

    /// With `agent.sessionInfo` off the page has no Session Info, so the action says so instead of
    /// reporting a toggle that changed nothing.
    @Test func sessionInfoTurnedOffRefusesInsteadOfToggling() {
        let registry = ActionRegistry.standard()
        registry.context = ActionContext(rawValue: .max)
        var toggles = 0
        #expect(registry.bindAgentPaneSessionInfo(isOn: { false }) { _ in toggles += 1 })
        let refusal = registry.capturingRefusal {
            registry.perform("agentPane.toggleSessionInfo", invocation: ActionInvocation(origin: .cli, focusRequested: true))
        }
        #expect(refusal == "Session Info is turned off in Settings.")
        #expect(toggles == 0)
    }
}
