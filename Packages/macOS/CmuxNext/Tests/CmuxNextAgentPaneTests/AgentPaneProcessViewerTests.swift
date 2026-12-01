import Foundation
import Testing
@testable import CmuxNextAgentPane
import CmuxNextDaemon

/// A background task's terminal at the pane boundary (background-task-terminal-DESIGN.md): a click
/// on a background task row posts `chat.processTerminal {toolCallId}`; the pane asks the App to
/// open `acpmux process show --follow` for that chat's tool call beside the chat, with the chat's
/// own acpmux, and refuses what it cannot vouch for.
@Suite
@MainActor
struct AgentPaneProcessViewerTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    static func request(_ toolCall: Any) -> AgentPaneRequest {
        AgentPaneRequest(body: ["method": "chat.processTerminal", "params": ["toolCallId": toolCall]])
    }

    @Test func theRequestNamesTheToolCall() {
        #expect(Self.request("toolu_01AbC") == .processTerminal(toolCall: "toolu_01AbC"))
        #expect(Self.request("") == .unsupported("chat.processTerminal"))
        #expect(Self.request("--help") == .unsupported("chat.processTerminal"), "an id that reads as an option")
        #expect(Self.request("a b") == .unsupported("chat.processTerminal"))
        #expect(Self.request(7) == .unsupported("chat.processTerminal"))
    }

    @Test func aLocalChatWithoutADaemonIsRefused() async {
        let model = AgentPaneModel(host: NoHost(), sessionId: "chat-1")
        var opened = 0
        model.header = AgentPaneHeaderHooks(run: { _, _ in }, tabState: { AgentPaneHeaderState() },
                                            openProcess: { _ in opened += 1; return true })
        #expect(await model.respond(to: Self.request("toolu_9"))["ok"] as? Bool != true, "no socket from a handshake")
        #expect(opened == 0)
    }

}
