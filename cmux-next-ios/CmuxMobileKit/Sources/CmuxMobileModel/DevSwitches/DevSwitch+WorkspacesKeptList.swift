import Foundation

extension DevSwitch {
    /// Whether a connection asks a Mac only for what changed since the list the phone kept
    /// (`KeptList` in CmuxMobileLive), or reads the whole list as pages every time, as before.
    /// Applies from the next connection.
    public static let workspacesKeptList = DevSwitch("workspaces.keptList", title: "Workspaces Kept List", default: "on", [
        "on": "Ask what changed since the kept list", "off": "Read the whole list every time",
    ])
}
