import Foundation

extension DevSwitch {
    /// Where a workspace's chrome sits around its top bar: one toolbar at the top (the page's
    /// ‹ › dock under Back) or the bottom thumb row (CmuxTabsKit `controlsEdge`; WorkspaceScreen
    /// reads it); the grid's bottom bar stays in both. Release builds default to bottom in code.
    public static let shellToolbarPlacement = DevSwitch("shell.toolbarPlacement", title: "Toolbar Placement", default: "top", [
        "top": "Top", "bottom": "Bottom (thumb row)",
    ])
}
