import CmuxNextAgentLanes
import CmuxNextWindowRules
import Foundation

extension MachineRegistry {
    /// The sidebar name (``machineName(_:)``) of the machine an acpmux peer is (``machineID(peer:)``).
    func machineName(peer: String) -> String? { machineID(peer: peer).flatMap { machineName($0) } }

    /// The machine an acpmux peer is: ``machineIDs(peer:)``'s first, so an SSH machine wins over a server of the same name.
    func machineID(peer: String) -> String? { machineIDs(peer: peer).first }

    /// The machines a name can mean, SSH machine first, then server (the established order: one computer is often
    /// both, an SSH machine and a paired server). Each kind resolves by id, then by one unique name (cmux-window-rules
    /// `remote::machine`): a name two SSH machines (or two servers) share means none of that kind. `ssh:NAME` or
    /// `server:NAME` asks one kind only.
    func machineIDs(peer: String) -> [String] {
        var name = Self.peerName(peer)
        var kinds: (ssh: Bool, server: Bool) = (true, true)
        for (prefix, only) in [("ssh:", (true, false)), ("server:", (false, true))] where name.lowercased().hasPrefix(prefix) {
            name = Self.peerName(String(name.dropFirst(prefix.count)))
            kinds = only
        }
        guard !name.isEmpty else { return [] }
        let pick = { (choices: [WindowRules.Machine]) -> String? in
            guard !choices.isEmpty, case .success(let index)? = WindowRules().machine(target: name, machines: choices, active: nil),
                  choices.indices.contains(index) else { return nil }
            return choices[index].id
        }
        let serverTargets = servers.map { WindowRules.Machine(id: $0.machineID, names: [Self.peerName($0.name)]) }
        return [kinds.ssh ? pick(sshTargets) : nil, kinds.server ? pick(serverTargets) : nil].compactMap { $0 }
    }

    /// Of the machines `peer` means (``machineIDs(peer:)``, SSH first), the first whose daemon is connected, else the
    /// first: a computer that is both an SSH machine and a paired server is whichever of the two the app reaches it by.
    func connectedMachineID(peer: String) -> String? {
        let ids = machineIDs(peer: peer)
        return ids.first { anyDaemon(machine: $0)?.connection != nil } ?? ids.first
    }

    /// Whether acpmux `peer` is machine `machineID`: any machine the name means, so a chat on a computer that is both
    /// an SSH machine and a paired server is that computer's whichever daemon lists it.
    func peer(_ peer: String, isMachine machineID: String) -> Bool { machineIDs(peer: peer).contains(machineID) }

    /// The daemon a `--machine` argument names: a machine id's, else ``connectedMachineID(peer:)``'s.
    func daemon(named machine: String) -> DaemonService? {
        daemon(machine: machine) ?? connectedMachineID(peer: machine).flatMap { daemon(machine: $0) }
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
