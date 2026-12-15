#if os(iOS)
import CmuxMobileModel
import CmuxTelemetryUplink

extension WorkspaceTabsSource {
    /// The feature the person is using on this screen: the tab in front by its kind, the chat face
    /// of a terminal tab as chat, Screen Sharing and a phone tab as gui. Nothing while the grid of
    /// cards shows or the screen is not up. Counters only (docs/OBSERVABILITY.md, `usage_window`).
    var usageFeature: FeatureUsage.Feature? {
        guard usageOnScreen, !isWarmUp, !gridShown, let workspace = workspaceSnapshot else { return nil }
        // The tab in front, as `activeTabID` reads it, from the last listing.
        let listed = Set(workspace.tabs.map(\.id))
        var id = openingTabID
        if let selectedTabID, listed.contains(selectedTabID) || (selectedTabID == Self.screenSharingTabID && isScreenSharingTabListed)
            || (selectedTabID == WorkspaceChiefTab.id && isChiefTabListed) {
            id = selectedTabID
        }
        guard let id else { return nil }
        if id == Self.screenSharingTabID { return .gui }
        if id == WorkspaceChiefTab.id { return nil }
        guard let tab = workspace.tabs.first(where: { $0.id == id }) else { return nil }
        switch tab.kind {
        case .terminal: return showsChatFace(tab, in: workspace) ? .chat : .terminal
        case .agent: return .chat
        case .browser: return .browser
        case .simulator: return .gui
        }
    }

    /// Tells the usage counters what this screen shows now. A change of feature ends the old one
    /// and begins the new one; the same feature again does nothing.
    func noteUsage() {
        usageSlot.show(usageFeature)
    }
}
#endif
