import Foundation

extension DevSwitch {
    /// Whether a Mac whose list was long is asked for one screen of rows (12) as its first page
    /// (`WorkspaceSync.asksScreenful`), or for the usual first page. Needs the progressive list on.
    /// Off: the read that follows a one-screen first page has not been checked on screen yet.
    /// Applies from the next connection.
    public static let workspacesFirstScreen = DevSwitch("workspaces.firstScreen", title: "Workspaces First Screen", default: "off", [
        "off": "The usual first page", "on": "One screen of rows first",
    ])
}
