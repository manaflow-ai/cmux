import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import enum CmuxNextLayout.NewChatPlacement

extension PaneController {
    /// New Agent Chat: a new agent tab in this pane, selected. It inherits
    /// the selected tab's context (`agentSeedFromSelectedTab`, #16620). `placed` false: never a chat dock.
    func newAgentTab(placed: Bool = true, then: (@MainActor (String) -> Void)? = nil) {
        openAgentTab(seed: agentSeedFromSelectedTab(), placed: placed, then: then)
    }

    /// A `cmux://session/<id>` link no tab shows: a new agent tab in this
    /// pane on that session, selected, as Duplicate Tab opens one; its page
    /// refuses a session the daemon does not have. `then` gets its id.
    func openAgentSession(_ session: String, then: (@MainActor (String) -> Void)? = nil) {
        openAgentTab(session: session, linked: true, then: then)
    }

    /// Duplicate Tab on an agent tab: the same session. A chat on another Mac's acpmux is refused.
    /// `then` places it (``NewTabSlot``).
    func duplicateAgentTab(_ key: String, then: (@MainActor (String) -> Void)? = nil) {
        let tabs = services.agentTabs
        guard tabs.record(for: tabs.tabKey(key))?.record.host == tabs.localHost else { return services.registry.refuse(RefusalStrings.agentTabOtherHost) }
        openAgentTab(session: tabs.session(of: key), placed: false, then: then) // beside its original, never in a chat dock
    }

    /// An agent chat tab in this pane on the workspace store, shown and selected at once
    /// (``AgentTabStore/openTab(in:session:seed:newTab:spare:linked:select:then:)``). False when
    /// the pane cannot hold one (refused with the reason). New chats open in the chat dock (NewChatPlacement) unless `placed` is false; `failed` when the store did not make it.
    @discardableResult
    func openAgentTab(session: String? = nil, seed: AgentPaneSeedSource? = nil,
                      newTab: (page: AgentPaneNewTab, handler: NewTabPageHandler)? = nil, spare: AgentPaneView? = nil,
                      linked: Bool = false, placed: Bool = true, select: Bool = true, place: RemoteChatPlace? = nil,
                      then: (@MainActor (String) -> Void)? = nil, failed: (@MainActor () -> Void)? = nil) -> Bool {
        // A new chat beside another computer's tab runs on that computer (D3), from this pane's tab even when it opens in a chat dock.
        guard let place = place ?? services.remoteTerminals.chatPlace(besides: selectedTab, home: daemon, asks: session == nil && newTab == nil) else {
            failed?()
            return false
        }
        drawIfOnScreen("new agent tab") // Cmd-T's tab must stay listed once the store replaces its stand-in
        let open = NewChatPlacement.opening(from: self, placed: placed && newTab == nil, select: select, then: then)
        return services.agentTabs.openTab(in: open.target, session: session, seed: seed, newTab: newTab, spare: spare,
                                          linked: linked, select: open.select, hidden: open.hidden, split: open.split,
                                          place: place, then: open.then, failed: failed)
    }
}
