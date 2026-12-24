import CmuxNextDaemon

extension DaemonService {
    /// Closes the workspace `id` with its terminals, unless a command or an agent runs in one of them.
    ///
    /// For a workspace a failed or cut-off import left half made: the person may already work in it, and after a
    /// reconnect the store may not know yet. So the store first catches up with the daemon, and a workspace whose
    /// state is not current stays open (the import's next run asks again).
    public func closeUnusedWorkspace(_ id: String) async {
        guard (try? await appliedThroughSyncBarrier()) != nil, store.session.hasCurrentSnapshot, let connection,
              let workspace = store.workspace(id: id), let key = workspace.key, !workspace.runsCommandOrAgent else { return }
        _ = try? await connection.closeWorkspace(key, endTerminals: true)
    }
}
