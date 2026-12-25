public import CmuxNextDaemon

/// The daemon steps of a move that makes a workspace: the move, then what the daemon's reply or its commit left out.
/// Daemon calls only: the app's moves choose the name and show the move and its outcome.
public nonisolated enum TabMoveNewWorkspace {
    /// Moves the tab into a new workspace at root `index`; the new workspace's key. `tabDrag`: the daemon serves
    /// `tab-drag-v1`, so the move's commit carries `transaction` and places the workspace; without it the workspace
    /// is made unplaced and then moved into place. `name` goes in the move's commit where the daemon takes one there
    /// (`namesInCommit`); else a second command names the workspace: the move already happened, so a failed rename
    /// leaves the default name and does not fail the move.
    public static func tab(_ surface: SurfaceID, index: Int?, name: String?, namesInCommit: Bool, tabDrag: Bool, besides before: Set<WorkspaceKey>,
                           transaction: ClientTransactionID, connection: DaemonConnection) async throws -> WorkspaceKey? {
        let result = try await connection.moveTabToNewWorkspace(surface, group: nil, index: index, name: namesInCommit ? name : nil,
                                                                transaction: tabDrag ? transaction : nil)
        let created = try await made(result.key, besides: before, connection: connection)
        if !tabDrag, let created, let index { _ = try await connection.moveWorkspace(created, to: index) }
        if !namesInCommit, let created, let name { _ = try? await connection.renameWorkspace(created, to: name) }
        return created
    }

    /// Moves the tab group into a new workspace (in `workspaceGroup`, at `index`); the new workspace's key. The
    /// workspace then takes `name`: a failed rename keeps the default name, and the move stands.
    public static func group(_ group: TabGroupID, workspaceGroup: WorkspaceGroupID?, index: Int?, name: String?, besides before: Set<WorkspaceKey>,
                             transaction: ClientTransactionID, connection: DaemonConnection) async throws -> WorkspaceKey? {
        let result = try await connection.moveTabGroupToNewWorkspace(group, workspaceGroup: workspaceGroup, index: index, transaction: transaction)
        let created = try await made(result.key, besides: before, connection: connection)
        if let created, let name { _ = try? await connection.renameWorkspace(created, to: name) }
        return created
    }

    /// The key of the workspace a move made: its reply's, or, from a reply that names none, the one the session
    /// lists now that `before` (the keys from before the move) does not have.
    private static func made(_ key: WorkspaceKey?, besides before: Set<WorkspaceKey>, connection: DaemonConnection) async throws -> WorkspaceKey? {
        if let key { return key }
        return try await connection.listWorkspaces().workspaces.compactMap(\.key).first { !before.contains($0) }
    }
}
