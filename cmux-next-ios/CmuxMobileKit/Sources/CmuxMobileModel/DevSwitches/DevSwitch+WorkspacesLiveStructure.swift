import Foundation

extension DevSwitch {
    /// The Workspaces list's live structure (I40 P1b prototype, `WorkspacesListController`): every
    /// change on the next frame, reorders included mid-scroll, every structure change animated, the
    /// rows on screen kept in place in the same pass. Off: today's list (reorders wait for the
    /// scroll to rest, nothing animates under a moving list).
    public static let workspacesLiveStructure = DevSwitch("workspaces.liveStructure", title: "Workspaces Live Structure", default: "off", [
        "off": "Off (reorders wait for rest)", "on": "On (next frame, animated, anchored)",
    ])
}
