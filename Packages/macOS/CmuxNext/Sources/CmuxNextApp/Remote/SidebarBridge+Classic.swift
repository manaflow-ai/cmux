import CmuxNextDaemon
import CmuxNextCloudUI
import CmuxNextRemote
import CmuxNextSidebar

extension SidebarBridge {
    /// A classic Cloud VM uses the same machine-section presentation as a Cloud v2 machine.
    /// Its session owns the compatibility link and daemon tree, so workspace rows stay on that VM.
    static func classicMachine(_ session: ClassicCloudMachineSession, machines: MachineRegistry) -> SidebarMachine {
        let status: SidebarMachine.Status
        switch session.status {
        case "failed": status = .failed
        case "offline": status = .offline
        case "connecting": status = .connecting
        default:
            status = session.daemon.connection == nil ? .connecting : .connected
        }
        return SidebarMachine(id: MachineID(session.machineID), name: session.name, kind: .cloud, status: status,
                              detail: "Classic cmux Cloud")
    }
}
