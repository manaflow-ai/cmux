import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextSidebar
import CmuxNextTabs

// Machine icons (`session-icon-v1`): the home daemon's session registry keeps
// each machine's icon on its session record.
extension MachineRegistry {
    func sessionID(machine machineID: String) -> String? {
        if let id = anyDaemon(machine: machineID)?.store.registryID { return id }
        return local.store.personal.sessionID(keyedBy: { Self.machineID(transport: $0.transport) }, machineID)
    }

    static func machineID(transport: JSONValue?) -> String? {
        guard let fields = transport.flatMap(SSHService.fields) else { return nil }
        switch fields["kind"] {
        case "local": return localID
        default: return SSHHost(transportFields: fields)?.machineID ?? ServerReach(transportFields: fields)?.machineID
        }
    }

    func icon(machine machineID: String) -> String? {
        guard let session = sessionID(machine: machineID) else { return nil }
        return local.store.personal.sessionIcon(session)?.icon
    }

    func withMachineIcons(_ sections: [SidebarRowSection]) -> [SidebarRowSection] {
        let asset = IconAssetImages.shared.sidebarIcon(owner: local)
        return sections.map { section in
            guard case .machine(var machine) = section.kind else { return section }
            machine.icon = SidebarMapping.machineIcon(icon(machine: machine.id.rawValue), asset: asset, device: SidebarMapping.deviceSymbol(kind: machine.kind, reported: anyDaemon(machine: machine.id.rawValue)?.store.identity?.machineSymbol))
            var drawn = section
            drawn.kind = .machine(machine)
            return drawn
        }
    }

    func shellTabIcon(machine machineID: String) -> TabIcon? {
        TabItem.shellMachineIcon(registry: TabUserIcon.shared.icon(icon(machine: machineID), asset: IconAssetImages.shared.tabIcon(owner: local)),
                                 isCloud: false, deviceSymbol: anyDaemon(machine: machineID)?.store.identity?.machineSymbol)
    }
}
