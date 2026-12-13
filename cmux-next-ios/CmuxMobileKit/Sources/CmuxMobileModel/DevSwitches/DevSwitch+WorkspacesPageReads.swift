import Foundation

extension DevSwitch {
    /// What an open workspace's bar reads for its title: the store's workspaces (every row of every
    /// Mac: any Mac update re-runs the bar over the page on screen), or the workspace as its tabs
    /// screen lists it (re-run only when this workspace's own title, Mac, folder or branch changes).
    /// Read at launch.
    public static let workspacesPageReads = DevSwitch("workspaces.pageReads", title: "Workspace Page Title Read", default: "store", [
        "store": "The store (re-run by every Mac update)", "listed": "This workspace as listed (re-run when it changes; next launch)",
    ])
}
