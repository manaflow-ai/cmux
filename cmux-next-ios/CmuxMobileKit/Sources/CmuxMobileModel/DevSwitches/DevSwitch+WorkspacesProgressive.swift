import Foundation

extension DevSwitch {
    /// Whether a long Workspaces list (over 300 rows) is live while its pages are read
    /// (`WorkspaceSync.progressiveEnabled`): the Mac's changes are applied to the rows read so far,
    /// or held until the last page, as before. Applies from the next connection.
    public static let workspacesProgressive = DevSwitch("workspaces.progressive", title: "Workspaces Progressive List", default: "on", [
        "on": "Live while the pages are read", "off": "Changes wait for the whole list",
    ])
}
