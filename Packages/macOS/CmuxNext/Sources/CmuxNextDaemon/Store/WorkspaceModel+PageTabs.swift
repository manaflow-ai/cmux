extension WorkspaceModel {
    /// The ids of this workspace's tabs that show the internal page `page` (`cmux.settings`), in screen, pane
    /// and tab order.
    public func tabIDs(showingPage page: String) -> [String] {
        screens.flatMap { $0.panes.flatMap { $0.tabs.filter { $0.page == page }.map(\.id) } }
    }
}
