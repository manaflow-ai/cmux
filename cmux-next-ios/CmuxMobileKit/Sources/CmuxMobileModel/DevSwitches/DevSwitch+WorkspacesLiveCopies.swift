import Foundation

extension DevSwitch {
    /// When the live Workspaces list (`workspaces.liveStructure`) copies a row that leaves the
    /// screen, to draw it out: after the apply, only the rows that left (the default), or before
    /// it, every row that might leave (the earlier way, two to twelve render-server round trips
    /// for each change of the list's structure).
    public static let workspacesLiveCopies = DevSwitch("workspaces.liveCopies", title: "Workspaces Live Copies", default: "after", [
        "after": "After the apply (only the rows that left)", "before": "Before the apply (every row that might leave)",
    ])
}
