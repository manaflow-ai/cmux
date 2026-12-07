import Testing
@testable import CmuxNextAgentPane

/// A chat's own "…" offers Switch to terminal on half of a terminal and chat pair (user 2026-11-20: bring back the
/// terminal/chat switch "inside the 3 dots thing"). The page runs the app's Toggle Terminal and Chat
/// (`palette.toggleTerminalChat`) on its own tab, on the person's fresh gesture in the pane, bound to the chat
/// whose menu offered it.
@MainActor
struct AgentPaneTerminalSwitchActionTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    static let toggle = "palette.toggleTerminalChat"

    @Test func theChatsMenuRunsToggleTerminalAndChatOnAGesture() async {
        let model = AgentPaneModel(host: NoHost())
        var ran: [String] = []
        model.onRunAction = { id, _ in ran.append(id); return .ran }
        #expect(await model.respond(to: .runAction(Self.toggle))["ok"] as? Bool != true)
        #expect(ran.isEmpty, "no gesture, no switch: page script cannot move the person's view")
        model.transport.gestures.record()
        #expect(await model.respond(to: .runAction(Self.toggle))["ok"] as? Bool == true)
        #expect(ran == [Self.toggle])
    }

    // A chat whose conversation a terminal holds asks for it back (`mode: chat`), from its banner or with a reply. It
    // needs the person's gesture too, and leaves the grant to the reply's own prompt, which goes on the same key press:
    // a take back that spent it left the reply "Not sent".
    @Test func askingForTheConversationBackNeedsAGestureAndLeavesItToTheReply() async {
        let model = AgentPaneModel(host: NoHost())
        var modes: [String?] = []
        model.onRunAction = { _, arguments in modes.append(arguments["mode"]); return .ran }
        #expect(await model.respond(to: .runAction(Self.toggle, mode: "chat"))["ok"] as? Bool != true)
        #expect(modes.isEmpty, "no gesture, no take back")
        model.transport.gestures.record()
        #expect(await model.respond(to: .runAction(Self.toggle, mode: "chat"))["ok"] as? Bool == true)
        #expect(modes == ["chat"])
        #expect(model.transport.gestures.consumeForSend(), "the reply's prompt still has its grant")
        // The switch the other way shows another tab: it spends the gesture, as before.
        model.transport.gestures.record()
        #expect(await model.respond(to: .runAction(Self.toggle))["ok"] as? Bool == true)
        #expect(!model.transport.gestures.consumeForSend())
    }
}
