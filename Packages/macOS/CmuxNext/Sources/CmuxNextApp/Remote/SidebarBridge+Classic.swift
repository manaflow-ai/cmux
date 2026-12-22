import CmuxNextAppCore
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSidebar

/// A Classic VM's sidebar header is its entry point, even before the daemon has listed a workspace.
@MainActor
enum ClassicCloudSidebar {
    static func remotes(_ machines: MachineRegistry) -> [(DaemonService, SidebarMachine, Bool, String?)] {
        let classic = machines.classic.map { ($0.daemon, ClassicCloudSidebarActions.header(
            SidebarBridge.machine(for: $0.daemon, name: $0.name, kind: .cloud), status: $0.status), true, String?.none) }
        return classic + machines.ssh.map { ($0.daemon, SidebarBridge.sshMachine($0, machines: machines), true, String?.none) }
    }

    static func handler(_ bridge: SidebarBridge) -> (SidebarIntent) -> Void {
        ClassicCloudSidebarActions.handler(model: bridge.model, fallback: { [weak bridge] in bridge?.handle($0) }) {
            [weak bridge] id, create in
            guard let services = bridge?.services, let session = services.machines.classicSession(id),
                  services.machines.daemon(machine: id) === session.daemon else { return }
            do {
                let daemon = try await session.open()
                guard let state = bridge?.state, services.machines.daemon(machine: id) === daemon else { return }
                // store-scan-allow: one click needs the first non-home, non-chat workspace in daemon order. No ID is known.
                if !create, let workspace = daemon.store.workspaces.first(where: {
                    !$0.isAnyHome && !$0.holdsOnlyAgentChats && services.machines.daemon(forWorkspace: $0.id) === daemon
                }) {
                    services.windows.show(workspaceID: workspace.id, in: state, from: .thisWindow)
                } else {
                    _ = try await services.windows.createWorkspace(WorkspaceSpawn(), on: daemon, into: state.id)
                }
            } catch {
                guard let state = bridge?.state, services.machines.classicSession(id) === session else { return }
                CloudPresenter.show(session.name, CloudStrings.errorText(error), failed: true, in: services.windows.controller(for: state.id)?.window)
            }
        }
    }
}
