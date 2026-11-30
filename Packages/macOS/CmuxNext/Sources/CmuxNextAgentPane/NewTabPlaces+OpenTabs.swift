public import CmuxNextDaemon

extension NewTabPlaces {
    /// `tabs` as the Open Tabs list of a split's New Tab page shows them (cx-jfo7), each a tab to
    /// move into the page's pane. New Tab pages and page tabs (Todo, Settings) are left out: a page
    /// tab is no place, as in the bar's tab rows (``place(_:)``), and showed its agent-home folder as a path.
    /// - Parameters:
    ///   - tabs: The workspace's tabs, in order.
    ///   - isAgent: Whether the tab with that id is an agent chat.
    ///   - isNewTabPage: Whether the agent tab with that id is a New Tab page.
    ///   - icon: A browser tab's favicon, as a `data:` URL.
    public func openTabs(_ tabs: [TabModel], isAgent: (String) -> Bool, isNewTabPage: (String) -> Bool,
                         icon: (TabModel) -> String?) -> [AgentPaneOmnibar.Tab] {
        tabs.compactMap { tab in
            if tab.page != nil { return nil }
            let agent = isAgent(tab.id)
            if agent, isNewTabPage(tab.id) { return nil }
            let kind: AgentPaneTabKind = agent ? .agent : tab.kind == .browser ? .browser : .terminal
            // An untitled shell is named by its folder, a page by its address, as the bar names them.
            return AgentPaneOmnibar.Tab(
                id: tab.id, kind: kind, title: place(tab)?.title ?? tab.displayTitle,
                detail: kind == .browser ? tab.url.map(Self.displayURL) : tab.cwd.map(abbreviated),
                icon: kind == .browser ? icon(tab) : nil
            )
        }
    }
}
