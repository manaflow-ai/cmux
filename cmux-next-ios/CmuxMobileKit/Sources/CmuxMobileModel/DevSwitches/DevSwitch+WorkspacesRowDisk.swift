import Foundation

extension DevSwitch {
    /// Where a Mac's workspace rows wait on disk past the ones kept in memory (`WorkspaceRawRows`):
    /// a SQLite table, or the append-only file it replaced. Read when a Mac's line is made, so a
    /// change takes hold at the next launch.
    public static let workspacesRowDisk = DevSwitch("workspaces.rowDisk", title: "Workspaces Row Disk", default: "sqlite", [
        "sqlite": "SQLite (a table by row key)", "file": "File (append-only, as before; from the next launch)",
    ])
}
