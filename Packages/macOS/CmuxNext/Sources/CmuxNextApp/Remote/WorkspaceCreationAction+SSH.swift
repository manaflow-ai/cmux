import CmuxNextActions
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextSidebarActions

extension WorkspaceCreationAction {
    /// Keep the requested host separate from its connection so missing hosts fail closed.
    static func destination(_ services: AppServices, _ invocation: ActionInvocation, _ sourceWindow: WindowController?) -> String? {
        let source = sourceWindow.flatMap { $0.sidebar.container.sidebarView.plusStyle == .off ? nil : $0 }
        return invocation.sidebarCreationMachine(workspace: source?.state.workspaceID, sidebar: source?.sidebar.model) { id in
            // Existing SSH rows can arrive before the sidebar has projected the group header.
            guard let owner = services.machines.daemon(forWorkspace: id), !owner.isLocal,
                  let host = services.machines.sshSession(owner.machineID) else { return nil }
            if host.isMarkingHostGroup { return owner.machineID }
            guard let session = owner.store.registryID, let store = services.sidebarDoc.activeStore else { return nil }
            return !store.hostGroupRemovalOps(session: session).isEmpty ? owner.machineID : nil
        }
    }

    /// The local socket survives a dropped carrier. Sending creation over it
    /// would replay the shortcut on recovery and move focus to the new shell.
    static func refuseDuringRedial(_ services: AppServices, machine: String?) -> Bool {
        guard let machine, services.machines.sshSession(machine)?.isRedialing == true else { return false }
        services.registry.refuse(WorkspaceVerbStrings.machineNotConnected)
        return true
    }

    /// Only inherit the active group's route for a person's untargeted tab.
    /// A tab explicitly named in another pane has its own destination.
    static func newDefaultTab(_ ctx: AppActionContext, _ invocation: ActionInvocation) {
        if invocation.origin == .user, !ctx.namesPane(invocation),
           let window = ctx.activeWindow, window.sidebar.container.sidebarView.plusStyle != .off,
           let machine = destination(ctx.services, invocation, window),
           refuseDuringRedial(ctx.services, machine: machine) { return }
        TabLifecycle.newTabOfPaneKind(ctx, invocation)
    }
}
