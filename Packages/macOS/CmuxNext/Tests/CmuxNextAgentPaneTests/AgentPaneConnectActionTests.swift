import AppKit
import CmuxNextActions
import Testing
@testable import CmuxNextAgentPane

/// The location row's connect choices (``AgentPaneModel/runAction(_:)``): SSH…, New Cloud Machine
/// and Open Cloud… (the Cloud page at its storefront, `#/get`, which lists the plan's sizes) run their
/// app action on the person's fresh gesture in the pane, never on page script alone.
@MainActor
struct AgentPaneConnectActionTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// The + menu's Search chats and Search pages open the command palette's chats and History
    /// search pages without a gesture; an action outside the pane's table stays refused.
    @Test func paletteSearchPagesRunWithoutAGesture() async {
        let model = AgentPaneModel(host: NoHost())
        var ran: [String] = []
        model.onRunAction = { id, args in ran.append(id); #expect(args.isEmpty); return .ran }
        #expect(await model.respond(to: .runAction("agentPane.searchChats"))["ok"] as? Bool == true)
        #expect(await model.respond(to: .runAction("history.search"))["ok"] as? Bool == true)
        #expect(await model.respond(to: .runAction("searchFiles"))["ok"] as? Bool != true)
        #expect(ran == ["agentPane.searchChats", "history.search"])
    }

    /// Which move a started chat's picker offers is the app's call: `pane.tabState` reports the moves
    /// the chat's own right-click menu offers now (the App hides Bring Back Local on a chat no move
    /// from this Mac put on its machine, and Move to Cloud on a chat of another machine).
    @Test func tabStateReportsTheMovesTheChatMenuOffers() async {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["cloudMove", "cloudBringBack"] { registry.bind(id, invoke: { _ in }) }
        registry.context = ActionContext(rawValue: .max)
        let model = AgentPaneModel(host: NoHost())
        model.header = AgentPaneHeaderHooks(run: { _, _ in }, tabState: { AgentPaneHeaderState() })
        var hidden: Set<ActionID> = ["cloudBringBack"]
        model.chatMenuItems = {
            let entries = ContextMenuCatalog.shared.entries(for: .agentChat, removing: hidden)
            let menu = registry.makeContextMenu(for: .agentChat, target: ActionTargetRef(kind: .tab, id: "tab_chat"),
                                                entries: entries, implied: [])
            let items = menu.items
            menu.removeAllItems()
            return items
        }
        let moves = { (await model.respond(to: .tabState(refresh: false))["value"] as? [String: Any])?["moves"] as? [String] }
        #expect(await moves() == ["cloudMove"])
        hidden = ["cloudMove"]
        #expect(await moves() == ["cloudBringBack"])
        hidden = ["cloudMove", "cloudBringBack"]
        #expect(await moves() == [])
    }

    @Test func sessionBoundActionDecodesItsChat() {
        #expect(AgentPaneRequest(body: ["method": "action.run", "params": ["id": "cloudBringBack", "session": "chat-a"]])
            == .runAction("cloudBringBack", session: "chat-a"))
        #expect(AgentPaneRequest(body: ["method": "action.run", "params": ["id": "cloudBringBack"]])
            == .runAction("cloudBringBack"))
        #expect(AgentPaneRequest(body: ["method": "action.run", "params": ["id": "cloudBringBack", "session": ""]])
            == .unsupported("action.run"))
        #expect(AgentPaneRequest(body: ["method": "action.run", "params": ["id": "cloudBringBack", "session": 7]])
            == .unsupported("action.run"))
    }

}
