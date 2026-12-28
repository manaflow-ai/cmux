import Foundation

/// A full-window helper: a workspace a helper app fills, as the Chief fills Home. Its page tab (`remote-layer`) is
/// the first tab of a pinned dock column, the column Home's own page sits in (`HomeDock`), so what holds for Chief's
/// window holds for it: alone, the column fills the window with no tab strip, and a split, a new tab or a link opens
/// in a column on its right. The tree is the truth, as for ``isWindowHome``: a workspace is one while its tree says
/// so, on every client and after a relaunch, with no record of the app's own.
extension WorkspaceModel {
    /// The page of a helper app's tab (the App's `InternalPageID.remoteLayer`).
    public static let helperPage = "remote-layer"

    /// The helper tab that fills this workspace; nil for every other workspace. Reads each pane's first tab only
    /// (`PaneModel.firstTab`), and a screen's columns only where that tab is a helper's: every sidebar row asks.
    public var windowHelperTab: TabModel? {
        for screen in screens {
            for pane in screen.panes {
                guard let tab = pane.firstTab, tab.page == Self.helperPage,
                      screen.columns.contains(where: { $0.dock?.isPinned == true && $0.layout.paneIDs.first == pane.handle })
                else { continue }
                return tab
            }
        }
        return nil
    }
}
