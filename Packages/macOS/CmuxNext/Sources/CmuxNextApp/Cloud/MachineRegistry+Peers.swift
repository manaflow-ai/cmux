import CmuxNextAgentLanes
import Foundation

extension MachineRegistry {
    /// The sidebar name (``machineName(_:)``) of the machine an acpmux peer is (``machineID(peer:)``).
    func machineName(peer: String) -> String? { machineID(peer: peer).flatMap { machineName($0) } }

    /// The machine an acpmux peer is: the connected SSH machine or server whose id, host, short
    /// host or sidebar name is the peer's name. Nil when no machine the app shows matches.
    func machineID(peer: String) -> String? {
        let wanted = peer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }
        if wanted == Self.localID { return Self.localID }
        return sshMachine(named: [peer])?.machineID
            ?? servers.first { [$0.machineID, $0.name].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted } }?.machineID
    }

    /// The SSH machine whose host, short host or sidebar name is one of `names` (any case, trailing dot ignored).
    func sshMachine(named names: [String]) -> SSHMachineSession? {
        let normalize = { (name: String) in
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return name.hasSuffix(".") ? String(name.dropLast()) : name
        }
        let wanted = Set(names.map(normalize).filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return nil }
        return ssh.first { session in
            [session.machineID, session.host.destination.host, session.host.destination.displayName, session.host.destination.description, session.host.destination.sshArgument, session.host.label]
                .contains { wanted.contains(normalize($0)) }
        }
    }

    /// The SSH machine whose route host or short display host is one of `names`. This intentionally
    /// ignores a custom sidebar label: tailnet discovery must match the route, not a person's title.
    func sshMachine(routeNames names: [String]) -> SSHMachineSession? {
        let normalize = { (name: String) in
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return name.hasSuffix(".") ? String(name.dropLast()) : name
        }
        let wanted = Set(names.map(normalize).filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return nil }
        return ssh.first { session in
            [session.host.destination.host, session.host.destination.displayName]
                .contains { wanted.contains(normalize($0)) }
        }
    }

    /// The other machines whose agent chats the sidebar's Priority view ranks, each reachable one's daemon tree under its sidebar name.
    var priorityMachines: [SidebarPriorityMachine] {
        remoteDaemons.compactMap { daemon in
            guard self.daemon(machine: daemon.machineID) != nil else { return nil }
            return SidebarPriorityMachine(name: tabBadge(daemon.machineID).flatMap { _ in machineName(daemon.machineID) }, store: daemon.store, machineID: daemon.machineID)
        }
    }
}
