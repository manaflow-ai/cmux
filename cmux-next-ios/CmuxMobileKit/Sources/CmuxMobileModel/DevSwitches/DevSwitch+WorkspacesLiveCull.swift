import Foundation

extension DevSwitch {
    /// How the live Workspaces list (`workspaces.liveStructure`), at rest, gives back the cells
    /// an apply left off screen (a row pushed past the screen's end keeps its cell until the
    /// list next scrolls): an invalidation that names nothing (the default), a one-point offset
    /// step and back, or not at all (the cells stay until the next scroll).
    public static let workspacesLiveCull = DevSwitch("workspaces.liveCull", title: "Workspaces Live Cull", default: "invalidate", [
        "invalidate": "Invalidate (no offset change)", "nudge": "Nudge (one point and back)", "off": "Off (cells stay until the next scroll)",
    ])
}
