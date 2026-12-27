import CmuxNextActions
import CmuxNextDaemon

/// Routes each action run to the machine that owns its explicit target.
///
/// Handlers command `services.activeDaemon`. Without routing that is the
/// active window's machine, so a context-menu or CLI run on a workspace,
/// tab, or group of another machine (another window, another sidebar
/// section) went to the wrong daemon. The registry's `invocationScope`
/// sets `services.routedDaemon` for the synchronous extent of the handler,
/// and `activeDaemon` returns it. Handlers resolve their daemon before any
/// `await` (never inside a detached Task), so the scope covers them.
enum ActionRouting {
    static func install(_ services: AppServices) {
        services.registry.invocationScope = { [weak services] invocation, body in
            guard let services else { return body() }
            let windows = services.windows.controllers
            let routed = daemon(for: invocation, daemons: services.machines.daemons(for: .find)) { windowID in
                windows.first { $0.state.id == windowID }.flatMap { services.machines.daemon(machine: $0.state.machineID) }
            }
            // A native context menu carries an explicit machine owner. If that
            // machine disappeared while the menu was open, refuse the action;
            // falling back to the active daemon could mutate a same-ID tab here.
            if invocation.targetMachineID != nil, routed == nil {
                services.registry.refuseNotFound("The target machine is no longer connected.")
                return
            }
            let previous = services.routedDaemon
            services.routedDaemon = routed ?? previous
            body()
            services.routedDaemon = previous
        }
    }

    /// The daemon owning the invocation's explicit target (`target`, else a
    /// workspace, tab, pane, or group argument), or nil for "the focused
    /// object's". `windowMachine` maps a window id to its machine's daemon.
    static func daemon(for invocation: ActionInvocation, daemons: [DaemonService],
                       windowMachine: (String) -> DaemonService?) -> DaemonService? {
        if let machine = invocation.targetMachineID { return daemons.first { $0.machineID == machine } }
        let arguments = ["workspace", "tab", "pane", "group"].compactMap { invocation[$0]?.targetValue }
        guard let target = invocation.target ?? arguments.first else { return nil }
        switch target.kind {
        case .machine:
            return daemons.first { $0.machineID == target.id }
        case .window:
            return windowMachine(target.id)
        case .workspace:
            return daemons.first { $0.store.workspace(id: target.id) != nil && ($0.isLocal || $0.store.isConnected) } ?? daemons.first { $0.store.workspace(id: target.id) != nil } // one Mac may be here twice
        case .workspaceGroup:
            return daemons.first { $0.store.group(WorkspaceGroupID(rawValue: target.id)) != nil }
        case .pane:
            return daemons.uniquePane(target.id)?.daemon
        case .tab:
            return daemons.first { $0.store.tab(id: target.id) != nil }
        case .tabGroup:
            return GroupOwnership.daemon(holdingTabGroup: TabGroupID(rawValue: target.id), in: daemons)
        case .screen:
            return daemons.first { $0.store.screen(id: target.id) != nil }
        case .screenGroup:
            return GroupOwnership.daemon(holdingScreenGroup: ScreenGroupID(rawValue: target.id), in: daemons)
        case .column, .browserProfile, .bookmark, .sidebarItem, .sidebarSection, .agentChat:
            // Browser profiles, bookmarks, the sidebar layout and the Priority
            // view's marks on a chat are personal state, not a machine daemon's.
            return nil
        case .profile:
            return daemons.first { $0.store.profile(ProfileID(rawValue: target.id)) != nil }
        }
    }
}
