import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import Testing
@testable import CmuxNextApp

/// Search Tabs (`tab.search`, and `tabs.search` from the same entries) names
/// a tab the way the tab strip does. An agent chat's record carries the
/// `about:blank` address of the page that draws it, and the page listed the
/// chat as "about:blank".
@MainActor
struct TabSearchAgentChatTitleTests {
    private static let host = "install:this-mac"

    @Test func anAgentChatIsListedByTheStripsNameNotItsRecord() throws {
        let daemon = DaemonService()
        var chat = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: "s-chat", harness: "claude"))
        let shell = TabSnapshot(surface: 2, kind: .pty, title: "zsh")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat, shell])])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "Transparent popover readability", screens: [screen]),
        ]))
        let workspace = try #require(daemon.store.workspaces.first)
        let tabs = AgentTabStore(build: nil, registry: ActionRegistry.standard(), environment: [:], showcase: true)
        tabs.localHost = Self.host
        var strip = TabTitleResolver(agentTabs: tabs)
        strip.workspaceName = workspace.displayName
        let chatTab = try #require(daemon.store.tab(surface: 1))
        let shown = strip.title(chatTab)
        #expect(!shown.lowercased().contains("about:blank"))

        let topology = ControlTopology(store: daemon.store, selectedTab: { _ in nil })
        let facts = ControlTabSearchFacts(titles: TabSearchFactsBuilder.titles([workspace], TabTitleResolver(agentTabs: tabs)))
        let entries = TabSearchEntries.entries(topology, facts)
        let listed = try #require(entries.first { $0.id == chatTab.id })
        #expect(listed.title == shown)
        // Other tabs keep their topology title.
        let shellTab = try #require(daemon.store.tab(surface: 2))
        #expect(entries.first { $0.id == shellTab.id }?.title == "zsh")
        #expect(!entries.contains { $0.title.lowercased().contains("about:blank") })
    }

    @Test func lazyWorkspaceNameSkipsNonAgentAndTitledChatWorkspacesAndPreservesUntitledFallback() throws {
        let daemon = DaemonService()
        let shellOnly = WorkspaceSnapshot(
            id: 1, key: nil, name: "Plain Terminal",
            screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, kind: .pty, title: "zsh")])])]
        )
        var titledChat = TabSnapshot(surface: 2, kind: .conversation, title: "Explicit Chat Title", url: "about:blank")
        titledChat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: "s-titled", harness: "claude"))
        let titledWorkspace = WorkspaceSnapshot(
            id: 2, key: nil, name: "Titled WS",
            screens: [ScreenSnapshot(id: 2, layout: .leaf(2), panes: [PaneSnapshot(id: 2, tabs: [titledChat])])]
        )
        var untitledChat = TabSnapshot(surface: 3, kind: .conversation, title: "about:blank", url: "about:blank")
        untitledChat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: "s-untitled", harness: "claude"))
        let untitledWorkspace = WorkspaceSnapshot(
            id: 3, key: nil, name: "Fix Hang Task",
            screens: [ScreenSnapshot(id: 3, layout: .leaf(3), panes: [PaneSnapshot(id: 3, tabs: [untitledChat])])]
        )
        daemon.store.apply(snapshot: DaemonTree(workspaces: [shellOnly, titledWorkspace, untitledWorkspace]))

        let tabs = AgentTabStore(build: nil, registry: ActionRegistry.standard(), environment: [:], showcase: true)
        tabs.localHost = Self.host
        let cache = ControlWorkspaceInfoCache()
        let shellTab = try #require(daemon.store.tab(surface: 1))
        let titledTab = try #require(daemon.store.tab(surface: 2))
        let untitledTab = try #require(daemon.store.tab(surface: 3))
        let first = TabSearchFactsBuilder.titles(daemon.store.workspaces, TabTitleResolver(agentTabs: tabs), cache: cache)
        #expect(first[titledTab.id] == "Explicit Chat Title")
        #expect(first[untitledTab.id] == "Fix Hang Task")
        #expect(first[shellTab.id] == nil)

        // Renaming the terminal-only workspace must not invalidate its cached title entry because workspaceName was never read.
        let buildsBefore = cache.tabTitles.workspaceBuilds
        daemon.store.workspace(handle: 1)?.name = "Renamed Terminal"
        _ = TabSearchFactsBuilder.titles(daemon.store.workspaces, TabTitleResolver(agentTabs: tabs), cache: cache)
        #expect(cache.tabTitles.workspaceBuilds == buildsBefore, "terminal-only workspace rename rebuilt tab titles cache")

        // Renaming the untitled-chat workspace DOES invalidate and update its fallback title.
        daemon.store.workspace(handle: 3)?.name = "Updated Hang Task"
        let after = TabSearchFactsBuilder.titles(daemon.store.workspaces, TabTitleResolver(agentTabs: tabs), cache: cache)
        #expect(after[untitledTab.id] == "Updated Hang Task")
    }
}
