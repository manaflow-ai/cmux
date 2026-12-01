import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// Two machines can list a chat under one tab id (a forked machine keeps its tab ids). The
/// follow-ups of #36767 (F1–F3): each path below finds its chat on its own machine.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct AgentTabsMachineFollowupTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    static func tabs() -> AgentTabStore {
        let tabs = AgentTabStore(build: nil, registry: ActionRegistry(), showcase: true)
        tabs.localHost = "install:machine-followup-test"
        tabs.remoteHostScoped = { _ in NoHost() }
        return tabs
    }

    /// F1: the header's "is this chat still shown" check reads the session on the chat's own machine.
    @Test func theHeaderStillShowsItsChatWhenAnotherMachineHasTheSameID() throws {
        let tabs = Self.tabs()
        let tree = DaemonStore()
        tabs.lookupScoped = { key in
            ["a", "b"].contains(key.machine) && key.key == "tab_forked"
                ? (AgentSessionRef(host: "install:machine-\(key.machine)", hostName: key.machine, session: "s-\(key.machine)", harness: "claude"), tree) : nil
        }
        let onA = try #require(tabs.view(for: "tab_forked", machine: "a"))
        _ = try #require(tabs.view(for: "tab_forked", machine: "b"))
        #expect(onA.model.header?.showsChat("s-a") == true, "machine a's chat read as no longer shown")
        #expect(onA.model.header?.showsChat("s-b") == false)
    }

    /// F2: a chat tab's fallback page handler finds its tab on the machine it was asked for. It runs
    /// the app on a same-tree daemon (``AgentChatActionFixture``), so it runs where the lane has one,
    /// as that fixture's other suites do.
    @Test(.enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
    func aChatsPageHandlerFindsItsTabWhenAnotherMachineHasTheSameID() async throws {
        try await AgentChatActionFixture.withApp { services, _ in
            let tabs = services.agentTabs
            let pane = try #require(services.windows.active?.focusedPane)
            let id = try #require(pane.pane.tabs.first?.id)
            let local = AgentTabKey(machine: services.daemon.machineID, key: id)
            tabs.newTabPages[local] = nil
            tabs.sessions[local] = "s-here"
            tabs.sessions[AgentTabKey(machine: "forked-machine", key: id)] = "s-there"
            #expect(tabs.pageHandler(id, machine: local.machine) != nil, "this Mac's chat lost its page handler to a same-id tab elsewhere")
        }
    }

}
