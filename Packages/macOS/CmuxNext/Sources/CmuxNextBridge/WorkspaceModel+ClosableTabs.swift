public import CmuxNextDaemon
import CmuxNextLayout
public import CmuxNextTabs

extension WorkspaceModel {
    /// The tabs a person's close can close: every tab but a pinned dock's first (Home's Chief, which the
    /// strip keeps: `PaneIntentRules.stripChrome` `keepsFirstTab`) and Home's page tab wherever it is (a
    /// window Home before its dock move holds it as its pane's only tab). The close-key rule counts them
    /// (cmux-window-rules `close_key`).
    public var closableTabCount: Int {
        screens.reduce(0) { count, screen in
            let pinned = Set(screen.columns.filter { $0.dock.map { LayoutMapping.dock($0).isPinned } == true }.flatMap(\.layout.paneIDs))
            return screen.panes.reduce(count) { count, pane in
                count + pane.tabs.indices.count { index in
                    !(index == 0 && pinned.contains(pane.handle)) && pane.tabs[index].page != Self.homeDockPage
                }
            }
        }
    }

    /// Home's page tabs (``homeDockPage``), which no close closes.
    public var homePageTabIDs: Set<String> {
        Set(screens.flatMap { $0.panes.flatMap { $0.tabs.filter { $0.page == Self.homeDockPage }.map(\.id) } })
    }
}

/// What one main window holds for the close-key rule (cmux-window-rules `close_key`): counts of what a person's
/// close can close, read from the store's models and the shown panes' strips.
public struct CloseKeyCounts: Equatable, Sendable {
    /// Closable tabs of the shown workspace; of them, the ones this Cmd-W closes.
    public var shownTabs = 0, tabsThisKeyCloses = 0
    /// The window's other workspaces that are not a Home; closable tabs of its other Homes.
    public var otherWorkspaces = 0, otherHomeTabs = 0

    /// - Parameters:
    ///   - shown: The shown workspace (under a top page, the parked one).
    ///   - others: The window's other workspaces; nil for one not known yet (a machine connecting), kept as one.
    ///   - strips: The shown panes' strips (a session-local tab the store does not list still counts).
    ///   - focused: The focused pane's strip; nil while a top page shows or no pane has the focus.
    @MainActor
    public init(shown: WorkspaceModel, others: [WorkspaceModel?], strips: [TabStripModel], focused: TabStripModel?) {
        let homePages = shown.homePageTabIDs
        shownTabs = max(shown.closableTabCount,
                        strips.reduce(0) { $0 + $1.orderedTabs.count { $0.isClosable && !homePages.contains($0.id.rawValue) } })
        if let focused, let selected = focused.selectedID {
            if let several = focused.keyboardCloseSelection(selected) { tabsThisKeyCloses = several.count }
            else if focused.keyboardClose(selected) == .close { tabsThisKeyCloses = 1 }
        }
        for other in others {
            guard let other else { otherWorkspaces += 1; continue }
            if other.isAnyHome { otherHomeTabs += other.closableTabCount } else { otherWorkspaces += 1 }
        }
    }
}
