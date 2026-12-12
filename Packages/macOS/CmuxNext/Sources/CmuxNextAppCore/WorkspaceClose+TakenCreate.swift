import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextSidebar

/// Close Workspace pressed while the window's creates are outstanding takes the newest of them
/// (`WorkspaceLanes.closeNewestCreate`), and its close waits in the window's lane behind the creates pressed before it.
/// The taken workspace leaves its window at the press as any closed workspace does (hidden as a closing one,
/// `ClosingWorkspaces`). This is the end of that close.
extension WorkspaceClose {
    /// The queued close of the taken create `id` has ended: nothing of it stays hidden. It waits first until the store
    /// of `daemon` (the workspace's machine) holds what the daemon answered, so a closed workspace is gone from the store
    /// when its row may list again, and no row comes back; one that the daemon did not close is listed again.
    ///
    /// A lane's close reports no result, so this shows no refusal toast. It runs outside the window's lane: the wait
    /// never holds the creates and closes pressed after it.
    @MainActor
    public static func takenCreateClosed(_ id: String, on daemon: DaemonService) async {
        guard ClosingWorkspaces.shared.ids.contains(id) else { return } // not hidden: its window's last row
        if let connection = daemon.connection { await daemon.appliedThroughReply(on: connection, after: "close taken create") }
        ClosingWorkspaces.shared.end(id, refused: false, in: nil)
    }
}
