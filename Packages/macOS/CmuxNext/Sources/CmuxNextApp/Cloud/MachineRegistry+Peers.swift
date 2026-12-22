import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextHomeEngine
import Foundation

extension MachineRegistry {
    /// The sidebar name (``machineName(_:)``) of the machine an acpmux peer is (``machineID(peer:)``).
    func machineName(peer: String) -> String? { machineID(peer: peer).flatMap { machineName($0) } }

    /// The machine an acpmux peer is: the SSH machine whose host, short host or sidebar name is the peer's name, else
    /// the Cloud machine or server of that name. Nil when no machine the app shows matches.
    func machineID(peer: String) -> String? {
        let wanted = peer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }
        let matches = { (names: [String]) in names.contains { $0.lowercased() == wanted } }
        return sshMachine(named: [wanted])?.machineID ?? servers.first { matches([$0.name]) }?.machineID
    }

    /// The non-local daemon of an acpmux peer whose name matches a registered SSH/Cloud machine.
    func peerDaemon(peer: String) -> DaemonService? { machineID(peer: peer).flatMap { daemon(machine: $0) }.flatMap { $0.isLocal ? nil : $0 } }

    /// The non-local daemon for chat tab `chat` on `machine` (remote tree or matched acpmux peer).
    func remoteDaemon(forChat chat: String, machine: String, tabs: AgentTabStore) -> DaemonService? {
        guard let id = tabs.remoteMachineID(of: chat, machine: machine) else { return nil }
        return daemon(machine: id).flatMap { $0.isLocal ? nil : $0 } ?? tabs.daemon(for: tabs.resolvedKey(tabs.tabKey(chat, machine: machine))).flatMap { $0.isLocal ? nil : $0 }
    }

    /// Git/diff link for `tab`: local, remote-tree/peer daemon, or nil (refused; never local fallback).
    func gitLink(for tab: TabModel, tabs: AgentTabStore, agentGit: AgentPaneGitLinks) -> AgentPaneGitLink? {
        guard let record = tab.agentSession else { return agentGit.local }
        let listed = daemon(forTab: tab), peer = tabs.peerName(of: tab.id, machine: listed.machineID)
        switch AgentPeerGitRoute.resolve(hostKind: tabs.hostKind(record, listedHere: listed.isLocal), peer: peer) {
        case .local: return agentGit.local
        case .remoteTree: return ((try? agentDaemon(forTab: tab)) ?? peer.flatMap { peerDaemon(peer: $0) }).map { agentGit.link(for: $0) }
        case .peer(let name): return peerDaemon(peer: name).map { agentGit.link(for: $0) }
        }
    }

    private static func normalizeHost(_ name: String) -> String { let s = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return s.hasSuffix(".") ? String(s.dropLast()) : s }
    func sshMachine(named names: [String]) -> SSHMachineSession? {
        let wanted = Set(names.map(Self.normalizeHost).filter { !$0.isEmpty }); guard !wanted.isEmpty else { return nil }
        return ssh.first { [$0.host.destination.host, $0.host.destination.displayName, $0.host.label].contains { wanted.contains(Self.normalizeHost($0)) } }
    }
    func sshMachine(routeNames names: [String]) -> SSHMachineSession? {
        let wanted = Set(names.map(Self.normalizeHost).filter { !$0.isEmpty }); guard !wanted.isEmpty else { return nil }
        return ssh.first { [$0.host.destination.host, $0.host.destination.displayName].contains { wanted.contains(Self.normalizeHost($0)) } }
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
