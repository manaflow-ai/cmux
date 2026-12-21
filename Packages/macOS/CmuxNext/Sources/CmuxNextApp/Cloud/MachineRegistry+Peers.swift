import CmuxNextAgentLanes
import CmuxNextWindowRules
import Foundation

extension MachineRegistry {
    /// The sidebar name (``machineName(_:)``) of the machine an acpmux peer is (``machineID(peer:)``).
    func machineName(peer: String) -> String? { machineID(peer: peer).flatMap { machineName($0) } }

    /// The machine an acpmux peer is: ``machineIDs(peer:)``'s first, so an SSH machine wins over a server of the same name.
    func machineID(peer: String) -> String? { machineIDs(peer: peer).first }

    /// The machines a name means, SSH machine first, then server (one computer is often both); `ssh:` or `server:` asks one.
    func machineIDs(peer: String) -> [String] {
        WindowRules().machineIDs(target: peer, kinds: ["ssh": sshTargets, "server": servers.map { .init(id: $0.machineID, names: [WindowRules.machineName($0.name)]) }])
    }

    /// Of ``machineIDs(peer:)``, the first whose daemon is connected, else the first.
    func connectedMachineID(peer: String) -> String? {
        let ids = machineIDs(peer: peer)
        return ids.first { anyDaemon(machine: $0)?.connection != nil } ?? ids.first
    }

    /// Whether acpmux `peer` is machine `machineID`: any machine the name means (``machineIDs(peer:)``).
    func peer(_ peer: String, isMachine machineID: String) -> Bool { machineIDs(peer: peer).contains(machineID) }

    /// The daemon a `--machine` argument names: a machine id's, else ``connectedMachineID(peer:)``'s.
    func daemon(named machine: String) -> DaemonService? {
        daemon(machine: machine) ?? connectedMachineID(peer: machine).flatMap { daemon(machine: $0) }
    }

    var sshTargets: [WindowRules.Machine] {
        ssh.map { session in
            let host = session.host, destination = host.destination
            return WindowRules.Machine(id: session.machineID, names: [host.label, destination.host, destination.displayName,
                                                                     destination.description, destination.sshArgument].map(WindowRules.machineName))
        }
    }

    /// Tailnet discovery matches the route, ignoring a custom sidebar label.
    func sshMachine(routeNames names: [String]) -> SSHMachineSession? {
        let normalize = { (name: String) in WindowRules.machineName(name).lowercased() }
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
