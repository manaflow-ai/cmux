import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import Testing
@testable import CmuxNextApp

/// The control topology says which agent tab is still on the New Tab page. The daemon lists a
/// New Tab page and an agent chat alike (`conversation`, about:blank), so a script driving
/// Cmd-T or a pane's "+" could not tell whether it got the New Tab page or a chat.
@MainActor
struct ControlNewTabPageFlagTests {
    private static let host = "install:this-mac"

    @Test func aNewTabPageIsFlaggedAndAChatIsNot() throws {
        let daemon = DaemonService()
        var page = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        page.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: nil, harness: "claude"))
        var chat = TabSnapshot(surface: 2, kind: .conversation, title: "about:blank", url: "about:blank")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: "s-chat", harness: "claude"))
        let shell = TabSnapshot(surface: 3, kind: .pty, title: "zsh")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page, chat, shell])])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let pageTab = try #require(daemon.store.tab(surface: 1))
        let resolver = TabTitleResolver(newTabPages: [pageTab.id])
        let facts = ControlPageFacts(newTabPage: { resolver.isNewTabPage($0) })

        let tabs = ControlTopology(store: daemon.store, selectedTab: { _ in nil }, pages: facts)
            .workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
        let byID = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        let chatTab = try #require(daemon.store.tab(surface: 2)), shellTab = try #require(daemon.store.tab(surface: 3))
        #expect(byID[pageTab.id]?.isNewTabPage == true)
        #expect(byID[chatTab.id]?.isNewTabPage == false)
        #expect(byID[shellTab.id]?.isNewTabPage == false)
        #expect(byID[pageTab.id]?.json["new_tab_page"] == .bool(true))
        #expect(byID[chatTab.id]?.json["new_tab_page"] == .bool(false))
        #expect(byID[shellTab.id]?.json["new_tab_page"] == .null)
    }
}
