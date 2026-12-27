import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextSidebar

/// The one-list sidebar's "Connecting to <host>…" rows (`ConnectingRowWindows`; the list has no
/// computer rows, cx-mdo0). The state is the link's and the daemon's (`SidebarBridge.sshStatus`).
enum SSHConnectingRows {
    /// `sections` with one pending row per SSH machine installing, or connecting because a person asked, lists no row
    /// here and lists in `window` (nil: any).
    static func adding(_ machines: MachineRegistry, to sections: [SidebarRowSection], window: String?, windows: ConnectingRowWindows) -> [SidebarRowSection] {
        var sections = sections
        for session in machines.ssh where (session.personConnectPending || session.linkStatus == .installing) && (window == nil || windows.owner(requestedBy: session.connectingWindow) == window) {
            let machineID = MachineID(session.machineID)
            if sections.first(where: { $0.machine?.id == machineID })?.workspaces.isEmpty == false { continue }
            let status = SidebarBridge.sshStatus(session, compatibility: machines.compatibility(of: session.daemon))
            guard status == .connecting || status == .installing else { continue }
            let row = ConnectingRowWindows.row(machineID: machineID, title: RemoteStrings.sidebarConnecting(session.host.label),
                                               stage: status == .installing ? RemoteStrings.detail(session) : nil)
            sections = ConnectingRowWindows.listing(row, at: session.connectingPlace, in: sections, home: NewWorkspacePlacements.home(machines)) {
                SidebarBridge.sshMachine(session, machines: machines)
            }
        }
        return sections
    }
}

extension WindowManager {
    func connectingRowWindows(making id: String?) -> ConnectingRowWindows { ConnectingRowWindows(open: controllers.map(\.state.id), incognito: isIncognito(window:), making: id) }
}
