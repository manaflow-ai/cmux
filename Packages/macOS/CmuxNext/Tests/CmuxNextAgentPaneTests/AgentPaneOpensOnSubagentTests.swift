import Testing
@testable import CmuxNextAgentPane

/// A tab opened on a subagent drew its chat's saved copy first: the chat's hat, rail and composer
/// with its rows hidden, and no loading mark. Its page now gets no copy and no kept tail of the
/// chat (``AgentPaneModel/opensOnSubagent``, AgentPaneView's page resources).
@MainActor
struct AgentPaneOpensOnSubagentTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    @Test func aChatTabOpensOnTheChat() {
        let model = AgentPaneModel(host: NoHost(), sessionId: "chat")
        #expect(!model.opensOnSubagent)
        model.pendingRevealTurn = "turn-1"
        #expect(!model.opensOnSubagent)
    }

    @Test func aTabOpenedOnASubagentOpensOnIt() {
        let model = AgentPaneModel(host: NoHost(), sessionId: "chat")
        model.pendingRevealTurn = AgentPaneShownSubagent.revealPrefix + "agent-1"
        #expect(model.opensOnSubagent)
    }

    @Test func aPageBuiltAgainOpensOnTheSubagentItShowed() {
        let model = AgentPaneModel(host: NoHost(), sessionId: "chat")
        model.shownSubagent = AgentPaneShownSubagent(subagent: "agent-1", session: "chat")
        #expect(model.opensOnSubagent)
        // Shown in another chat: this tab's chat opens as itself.
        model.shownSubagent = AgentPaneShownSubagent(subagent: "agent-1", session: "other")
        #expect(!model.opensOnSubagent)
    }

    @Test func aPageWakingFromASubagentPaneOpensOnIt() {
        let model = AgentPaneModel(host: NoHost(), sessionId: "chat")
        var wake = AgentPaneWakeState()
        wake.subagentPane = "agent-1"
        model.pendingWake = wake
        #expect(model.opensOnSubagent)
    }
}
