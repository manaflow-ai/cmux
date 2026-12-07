import CmuxNextDaemon
import CmuxNextNotifications

typealias WorkspaceUnreadMark = CmuxNextNotifications.WorkspaceUnreadMark

extension WorkspaceUnreadMark {
    /// Sets or clears the mark on each workspace, through the daemon whose tree holds it.
    static func set(_ marked: Bool, on workspaces: [WorkspaceModel], machines: MachineRegistry) {
        for (workspace, daemon) in routes(workspaces, machines: machines) { set(marked, on: [workspace], daemon: daemon) }
    }

    static func routes(_ workspaces: [WorkspaceModel], machines: MachineRegistry) -> [(workspace: WorkspaceModel, daemon: DaemonService)] {
        routes(workspaces, daemons: machines.daemons)
    }
}
