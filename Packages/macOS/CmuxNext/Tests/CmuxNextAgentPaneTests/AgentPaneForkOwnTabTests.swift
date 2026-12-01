import Testing
@testable import CmuxNextAgentPane

/// Leo 2026-10-13 (cosmic-gray): a new chat made from this one (a fork, a Continue In…) took over
/// the chat's tab, so the chat itself left the sidebar. The page asks the host to open the new
/// chat in a tab of its own (`chat.openTab`): the chat keeps its tab and its session.
@Suite
@MainActor
struct AgentPaneForkOwnTabTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// The sessions the host opened a tab on.
    @MainActor private final class Opened {
        var ids: [String] = []
        var destinations: [AgentForkDestination] = []
    }

    private static func pane(opens: Bool = true, opened: Opened = Opened()) -> AgentPaneModel {
        let model = AgentPaneModel(host: NoHost(), sessionId: "chat")
        model.header = AgentPaneHeaderHooks(run: { _, _ in }, tabState: { AgentPaneHeaderState() }, openTab: { id, destination in
            opened.ids.append(id)
            opened.destinations.append(destination)
            return opens
        })
        return model
    }

    private static func openTab(_ session: String, placement: String? = nil) -> AgentPaneRequest {
        var params: [String: Any] = ["sessionId": session]
        if let placement { params["placement"] = placement }
        return AgentPaneRequest(body: ["method": "chat.openTab", "params": params])
    }

    /// The palette's Fork Conversation step and the chat's right-click Fork name a destination
    /// (`placement`); the host opens the fork there. No placement (the chat page's own Fork, an
    /// older page) uses the default destination; an unknown one uses the same default.
    @Test(arguments: [
        ("right", AgentForkDestination.right), ("left", .left), ("up", .up), ("down", .down),
        ("tab", .tab), ("workspace", .workspace), ("window", .window),
    ])

    @Test func onlyASessionThisPaneMadeOpensAndNeverTheChatItself() async {
        let opened = Opened()
        let model = Self.pane(opened: opened)
        _ = await model.respond(to: Self.openTab("someone-elses"))
        _ = await model.respond(to: Self.openTab("chat"))
        #expect(opened.ids.isEmpty)
    }

}
