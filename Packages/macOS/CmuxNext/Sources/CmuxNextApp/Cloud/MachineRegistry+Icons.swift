import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextSidebar
import CmuxNextTabs

// Machine icons (`session-icon-v1`, cx-qno.11.4): the home daemon's session
// registry keeps each machine's icon on its session record. The app only
// reads the record and sends `set-session-icon`; the daemon validates and
// stores it.
extension MachineRegistry {
    /// The session id the home registry keys machine `machineID` by: its
    /// daemon's `registry_id`, the id `SessionRegistrar` records it under
    /// with `put-session` (this Mac's own row included). Before that daemon
    /// loads this run (an SSH host that is down, a stopped Cloud machine, an
    /// unreachable server), the home record whose `transport` names it.
    func sessionID(machine machineID: String, recorded: [String: String]? = nil) -> String? {
        if let id = anyDaemon(machine: machineID)?.store.registryID { return id }
        return recorded.map { $0[machineID] } ?? local.store.personal.sessionIcons.first { Self.machineID(transport: $0.transport) == machineID }?.id
    }

    /// The machine a registry `transport` (`SessionRegistrar.transport`)
    /// names, read back as the services that restore it read it: this Mac,
    /// a Cloud machine's id, an SSH route (`SSHService.restore`) or a paired
    /// server's host (`ServerReachService.restore`); nil for anything else.
    static func machineID(transport: JSONValue?) -> String? {
        guard let fields = transport.flatMap(SSHService.fields) else { return nil }
        switch fields["kind"] {
        case "local": return localID
        case "cloud": return fields["machine"]
        default: return SSHHost(transportFields: fields)?.machineID ?? ServerReach(transportFields: fields)?.machineID
        }
    }

    /// Machine `machineID`'s icon value in the home session registry; nil
    /// when it has none or is not recorded yet.
    func icon(machine machineID: String, recorded: [String: String]? = nil) -> String? {
        guard let session = sessionID(machine: machineID, recorded: recorded) else { return nil }
        return local.store.personal.sessionIcon(session)?.icon
    }

    /// `sections` with each machine header carrying its icon (`PersonalStore.sessionIcons`, no heartbeat; a stored asset
    /// from the home daemon), else its device (`SidebarMapping.deviceSymbol`: a Cloud machine's cloud, a Mac mini...).
    func withMachineIcons(_ sections: [SidebarRowSection]) -> [SidebarRowSection] {
        let asset = IconAssetImages.shared.sidebarIcon(owner: local) // records by machine: one parse a pass, not one a header (176 machines)
        let recorded = local.store.personal.sessionIcons.reduce(into: [String: String]()) { if let m = Self.machineID(transport: $1.transport), $0[m] == nil { $0[m] = $1.id } }
        return sections.map { section in
            guard case .machine(var machine) = section.kind else { return section }
            machine.icon = SidebarMapping.machineIcon(icon(machine: machine.id.rawValue, recorded: recorded), asset: asset, device: SidebarMapping.deviceSymbol(kind: machine.kind, reported: anyDaemon(machine: machine.id.rawValue)?.store.identity?.machineSymbol))
            var drawn = section
            drawn.kind = .machine(machine)
            return drawn
        }
    }

    /// Machine `machineID`'s icon as its shell tabs draw it (`tabs.shellIconTheme` machine, TabItem+ShellIconTheme):
    /// its header's icon, else a Cloud machine's cloud, else its device's symbol.
    func shellTabIcon(machine machineID: String) -> TabIcon? {
        TabItem.shellMachineIcon(registry: TabUserIcon.shared.icon(icon(machine: machineID), asset: IconAssetImages.shared.tabIcon(owner: local)),
                                 isCloud: session(machineID) != nil, deviceSymbol: anyDaemon(machine: machineID)?.store.identity?.machineSymbol)
    }
}
