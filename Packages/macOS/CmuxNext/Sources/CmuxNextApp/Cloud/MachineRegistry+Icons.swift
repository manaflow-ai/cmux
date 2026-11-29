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
    func sessionID(machine machineID: String) -> String? {
        if let id = anyDaemon(machine: machineID)?.store.registryID { return id }
        return recordedSessionIDs()[machineID]
    }

    /// Each machine a home session record's `transport` names, to that record's id (the first record wins, as a scan
    /// would). Observes `sessionIcons` as the scan did; rebuilt only when the list was set again.
    private func recordedSessionIDs() -> [String: String] {
        let personal = local.store.personal
        let icons = personal.sessionIcons
        let key = (ObjectIdentifier(personal), personal.sessionIconsGeneration)
        if let cached = sessionIDsByMachine, cached.store == key.0, cached.generation == key.1 { return cached.ids }
        var ids: [String: String] = [:]
        for record in icons {
            guard let machine = Self.machineID(transport: record.transport), ids[machine] == nil else { continue }
            ids[machine] = record.id
        }
        sessionIDsByMachine = (key.0, key.1, ids)
        sessionIDsByMachineBuilds += 1
        return ids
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
    func icon(machine machineID: String) -> String? {
        guard let session = sessionID(machine: machineID) else { return nil }
        return local.store.personal.sessionIcon(session)?.icon
    }

    /// `sections` with each machine header carrying its icon (`PersonalStore.sessionIcons`, no heartbeat; a stored asset
    /// from the home daemon), else its device (`SidebarMapping.deviceSymbol`: a Cloud machine's cloud, a Mac mini...).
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

    /// Machine `machineID`'s icon as its shell tabs draw it (`tabs.shellIconTheme` machine, TabItem+ShellIconTheme):
    /// its header's icon, else a Cloud machine's cloud, else its device's symbol.
    func shellTabIcon(machine machineID: String) -> TabIcon? {
        TabItem.shellMachineIcon(registry: TabUserIcon.shared.icon(icon(machine: machineID), asset: IconAssetImages.shared.tabIcon(owner: local)),
                                 isCloud: session(machineID) != nil, deviceSymbol: anyDaemon(machine: machineID)?.store.identity?.machineSymbol)
    }
}
