import Foundation

extension DevSwitch {
    /// How a connection reads a Mac's first Workspaces list (`WorkspaceSync.listsFirstPage`): its
    /// first page in the setup round trip, shown while the rest are read, or the whole tree as one
    /// reply. Applies from the next connection.
    public static let workspacesFirstList = DevSwitch("workspaces.firstList", title: "Workspaces First List", default: "pages", [
        "pages": "First page, then the rest", "whole": "Whole list in one reply",
    ])
}
