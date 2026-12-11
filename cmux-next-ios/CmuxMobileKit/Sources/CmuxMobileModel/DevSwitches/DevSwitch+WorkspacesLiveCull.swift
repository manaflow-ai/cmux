import Foundation

extension DevSwitch {
    /// Whether the live Workspaces list (`workspaces.liveStructure`), at rest, gives back the
    /// cells an apply left off screen: the collection view hides the cell of a row pushed past
    /// the screen's end but keeps it for that row until the list next scrolls.
    public static let workspacesLiveCull = DevSwitch("workspaces.liveCull", title: "Workspaces Live Cull", default: "on", [
        "on": "On (a list at rest gives the cells back)", "off": "Off (cells stay until the next scroll)",
    ])
}
