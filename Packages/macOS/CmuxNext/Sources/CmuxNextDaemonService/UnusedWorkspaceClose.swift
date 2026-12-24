import CmuxNextDaemon

/// Closes a workspace a failed or cut-off import left half made, unless the person already works in it.
public struct UnusedWorkspaceClose {
    public init() {}
    /// Closes the workspace `id` of `daemon` with its terminals, unless a command or an agent runs in one of them.
    ///
    /// After a reconnect the store may not know yet what runs. So it first catches up with the daemon, and a
    /// workspace whose state is not current stays open (the import's next run asks again).
    @MainActor
    public static func close(_ id: String, on daemon: DaemonService) async {
        guard (try? await daemon.appliedThroughSyncBarrier()) != nil, daemon.store.session.hasCurrentSnapshot,
              let connection = daemon.connection, let workspace = daemon.store.workspace(id: id), let key = workspace.key,
              !workspace.runsCommandOrAgent else { return }
        _ = try? await connection.closeWorkspace(key, endTerminals: true)
    }
}
