import Foundation

extension DevSwitch {
    /// How many workspaces keep their tabs, panes and screens in memory (`WorkspacePayloads`): the
    /// ones used last. The rest wait in this run's database and are read back when asked for.
    public static let workspacesRowWindow = DevSwitch("workspaces.rowWindow", title: "Workspaces Row Window", default: "1000", [
        "1000": "1,000 workspaces in memory", "300": "300 workspaces in memory", "off": "Every workspace in memory",
    ])
}
