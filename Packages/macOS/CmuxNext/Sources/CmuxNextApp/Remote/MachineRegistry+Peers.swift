import CmuxNextAgentLanes
import Foundation

extension MachineRegistry {
    func machineName(peer: String) -> String? { machineID(peer: peer).flatMap { machineName($0) } }

    func machineID(peer: String) -> String? {
        let wanted = peer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }
        let matches = { (names: [String]) in names.contains { $0.lowercased() == wanted } }
        return sshMachine(named: [wanted])?.machineID ?? servers.first { matches([$0.name]) }?.machineID
    }

    func sshMachine(named names: [String]) -> SSHMachineSession? {
        let normalize = { (name: String) in
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return name.hasSuffix(".") ? String(name.dropLast()) : name
        }
        let wanted = Set(names.map(normalize).filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return nil }
        return ssh.first { session in
            [session.host.destination.host, session.host.destination.displayName, session.host.label]
                .contains { wanted.contains(normalize($0)) }
        }
    }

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

    var priorityMachines: [SidebarPriorityMachine] {
        remoteDaemons.compactMap { daemon in
            guard self.daemon(machine: daemon.machineID) != nil else { return nil }
            return SidebarPriorityMachine(name: tabBadge(daemon.machineID).flatMap { _ in machineName(daemon.machineID) }, store: daemon.store)
        }
    }
}
