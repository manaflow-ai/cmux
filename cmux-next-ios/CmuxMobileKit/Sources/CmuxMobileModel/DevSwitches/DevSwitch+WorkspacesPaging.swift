import Foundation

extension DevSwitch {
    /// Whether the Workspaces list shows its workspaces a page at a time (`WorkspacesListPages`:
    /// 100, and 100 more as the list nears its end) or every one of them at once.
    public static let workspacesPaging = DevSwitch("workspaces.paging", title: "Workspaces Paging", default: "100", [
        "100": "100 workspaces a page", "off": "Every workspace at once",
    ])
}
