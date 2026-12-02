public import CmuxNextDaemon

extension Sequence where Element == DaemonService {
    /// Every workspace these daemons list, by `WorkspaceModel.id`, with the first daemon (in sequence order) that lists
    /// it: as `MachineRegistry.workspace(id:)` resolves an id over `MachineRegistry.daemons` (this Mac first, then
    /// each remote). It reads each daemon's list once, for a pass that resolves many ids:
    /// `WindowManager.reconcileMembership` asked `workspace(id:)` per id, about once per id per remote machine, each
    /// a walk and retain of the remote daemons (field hang 8037fb8209, 437426f459, 406e88c3fc).
    @MainActor public func workspaceIndex() -> [String: (WorkspaceModel, DaemonService)] {
        var index: [String: (WorkspaceModel, DaemonService)] = [:]
        for daemon in self {
            for workspace in daemon.store.workspaces where index[workspace.id] == nil { index[workspace.id] = (workspace, daemon) }
        }
        return index
    }
}
