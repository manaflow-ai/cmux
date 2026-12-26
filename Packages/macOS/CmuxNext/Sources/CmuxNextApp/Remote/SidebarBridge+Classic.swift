import CmuxNextAppCore
import CmuxNextCloudUI
import CmuxNextDaemonService
import CmuxNextSidebar

/// A Classic VM's sidebar header is its entry point, even before the daemon has listed a workspace.
@MainActor struct ClassicCloudSidebar {
    let machines: MachineRegistry
    func sidebarRemotes() -> [(DaemonService, SidebarMachine, Bool, String?)] {
        let rows = machines.classic.map { ($0.daemon,
            SidebarBridge.machine(for: $0.daemon, name: $0.name, kind: .cloud).classicHeader(status: $0.headerStatus), true, String?.none) }
        return rows + machines.ssh.map { ($0.daemon, SidebarBridge.sshMachine($0, machines: machines), true, String?.none) }
    }

    func handler(for bridge: SidebarBridge) -> (SidebarIntent) -> Void {
        ClassicCloudSidebarActions(model: bridge.model).classicIntentHandler(fallback: { [weak bridge] in bridge?.handle($0) }) {
            [weak bridge] id, create in
            guard let services = bridge?.services, let state = bridge?.state else { return }
            await ClassicCloudController(services: services, in: state).openReporting(id, create: create)
        }
    }
}
