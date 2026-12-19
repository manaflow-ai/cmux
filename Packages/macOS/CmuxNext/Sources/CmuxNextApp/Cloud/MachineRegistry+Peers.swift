import CmuxNextAgentLanes
import CmuxNextWindowRules
import Foundation

extension MachineRegistry {
    /// The sidebar name (``machineName(_:)``) of the machine an acpmux peer is (``machineID(peer:)``).
    func machineName(peer: String) -> String? { machineID(peer: peer).flatMap { machineName($0) } }

    /// Use the SSH action's id-first, unique-name rule across all remote workspace targets.
    func machineID(peer: String) -> String? {
        let name = Self.peerName(peer)
        guard !name.isEmpty else { return nil }
        let choices = sshTargets + servers.map { WindowRules.Machine(id: $0.machineID, names: [Self.peerName($0.name)]) }
        guard case .success(let index)? = WindowRules().machine(target: name, machines: choices, active: nil),
              choices.indices.contains(index) else { return nil }
        return choices[index].id
    }

    var sshTargets: [WindowRules.Machine] {
        ssh.map { session in
            let host = session.host, destination = host.destination
            return WindowRules.Machine(id: session.machineID, names: [host.label, destination.host, destination.displayName,
                                                                     destination.description, destination.sshArgument].map(Self.peerName))
        }
    }

    nonisolated static func peerName(_ name: String) -> String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.hasSuffix(".") ? String(value.dropLast()) : value
    }

    /// Tailnet discovery matches the route, ignoring a custom sidebar label.
    func sshMachine(routeNames names: [String]) -> SSHMachineSession? {
        let normalize = { (name: String) in Self.peerName(name).lowercased() }
        let wanted = Set(names.map(normalize).filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return nil }
        return ssh.first { session in
            [session.host.destination.host, session.host.destination.displayName]
                .contains { wanted.contains(normalize($0)) }
        }
    }

    /// The other machines whose agent chats the sidebar's Priority view ranks: each reachable
    /// one's daemon tree under its sidebar name. A tree that runs on this Mac (``tabBadge(_:)``
    /// nil: a server reached at a Unix socket here) is named as this Mac is.
    var priorityMachines: [SidebarPriorityMachine] {
        remoteDaemons.compactMap { daemon in
            guard self.daemon(machine: daemon.machineID) != nil else { return nil }
            return SidebarPriorityMachine(name: tabBadge(daemon.machineID).flatMap { _ in machineName(daemon.machineID) }, store: daemon.store, machineID: daemon.machineID)
        }
    }
}
