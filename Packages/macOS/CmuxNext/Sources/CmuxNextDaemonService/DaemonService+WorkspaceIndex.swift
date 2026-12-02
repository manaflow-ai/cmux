public import CmuxNextDaemon

extension Sequence where Element == DaemonService {
    /// Every workspace these daemons list, by `WorkspaceModel.id`, with the first daemon (in sequence order) that lists
    /// it: as `MachineRegistry.workspace(id:)` resolves an id over `MachineRegistry.daemons` (this Mac first, then
    /// each remote). It reads each daemon's list once, for a pass that resolves many ids:
    /// a single membership pass can resolve every ID without repeatedly traversing the remote daemons.
    @MainActor public func workspaceIndex() -> [String: (WorkspaceModel, DaemonService)] {
        var index: [String: (WorkspaceModel, DaemonService)] = [:]
        for daemon in self {
            for workspace in daemon.store.workspaces where index[workspace.id] == nil { index[workspace.id] = (workspace, daemon) }
        }
        return index
    }
}
