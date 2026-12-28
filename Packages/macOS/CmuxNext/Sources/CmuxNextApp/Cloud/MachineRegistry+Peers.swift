import CmuxNextActions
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

    /// Resolves a peer strictly by exact canonical route/machine identity (never sidebar labels or short-host guesses), failing closed on ambiguity.
    func canonicalPeerMachineID(peer: String) -> String? {
        let sshIDs = ssh.map { ($0.machineID, [$0.machineID, $0.host.destination.host, $0.host.destination.description, $0.host.destination.route]) }
        let serverIDs: [(String, [String])] = servers.compactMap { s in
            switch s.reach.route { case .unix: nil; case .ssh(let h): (s.machineID, [s.machineID, s.reach.hostID, s.reach.installID, h.destination.host, h.destination.description, h.destination.route]); case .overlay: (s.machineID, [s.machineID, s.reach.hostID, s.reach.installID]) }
        }
        return AgentPeerGitRoute.uniqueMatch(peer: peer, candidates: sshIDs + serverIDs)
    }
    func peerDaemon(peer: String) -> DaemonService? { canonicalPeerMachineID(peer: peer).flatMap { daemon(machine: $0) }.flatMap { $0.isLocal ? nil : $0 } }
    func remoteDaemon(forChat chat: String, machine: String, tabs: AgentTabStore) -> DaemonService? {
        guard let id = tabs.remoteMachineID(of: chat, machine: machine) else { return nil }
        return daemon(machine: id).flatMap { $0.isLocal ? nil : $0 } ?? tabs.daemon(for: tabs.resolvedKey(tabs.tabKey(chat, machine: machine))).flatMap { $0.isLocal ? nil : $0 }
    }
    /// The machine whose shell or filesystem owns a tab: `.local` for this Mac, `.remote(daemon)`
    /// for a remote workspace tab or a resolved acpmux peer chat, or `.unresolvedRemote` when a
    /// remote/peer chat cannot resolve its daemon (callers must fail closed, never falling back to
    /// this Mac's local shell or filesystem).
    enum TabMachineResolution {
        case local
        case remote(DaemonService)
        case unresolvedRemote
    }

    func toolMachine(for tab: TabModel?, listedOn listed: DaemonService, tabs: AgentTabStore) -> TabMachineResolution {
        guard let tab, let record = tab.agentSession else { return listed.isLocal ? .local : .remote(listed) }
        let peer = tabs.peerName(of: tab.id, machine: listed.machineID)
        switch AgentPeerGitRoute.resolve(hostKind: tabs.hostKind(record, listedHere: listed.isLocal), peer: peer) {
        case .local: return listed.isLocal ? .local : .remote(listed)
        case .remoteTree:
            if let daemon = (try? agentDaemon(forTab: tab)) ?? peer.flatMap({ peerDaemon(peer: $0) }) ?? (listed.isLocal ? nil : listed) {
                return .remote(daemon)
            }
            return .unresolvedRemote
        case .peer(let name):
            guard let daemon = peerDaemon(peer: name) else { return .unresolvedRemote }
            return .remote(daemon)
        }
    }

    func remoteFileDaemon(for tab: TabModel?, listedOn listed: DaemonService, tabs: AgentTabStore) throws -> DaemonService? {
        switch toolMachine(for: tab, listedOn: listed, tabs: tabs) {
        case .local: nil
        case .remote(let daemon): daemon
        case .unresolvedRemote: throw ActionFailure(message: WorkspaceVerbStrings.machineNotConnected)
        }
    }

    func gitLink(for tab: TabModel, tabs: AgentTabStore, agentGit: AgentPaneGitLinks) -> AgentPaneGitLink? {
        guard let record = tab.agentSession else { return agentGit.local }
        let listed = daemon(forTab: tab), peer = tabs.peerName(of: tab.id, machine: listed.machineID)
        switch AgentPeerGitRoute.resolve(hostKind: tabs.hostKind(record, listedHere: listed.isLocal), peer: peer) { case .local: return agentGit.local; case .remoteTree: return ((try? agentDaemon(forTab: tab)) ?? peer.flatMap { peerDaemon(peer: $0) }).map { agentGit.link(for: $0) }; case .peer(let name): return peerDaemon(peer: name).map { agentGit.link(for: $0) } }
    }
    func sshMachine(named names: [String]) -> SSHMachineSession? {
        let wanted = Set(names.map(AgentPeerGitRoute.normalizeIdentity).filter { !$0.isEmpty }); guard !wanted.isEmpty else { return nil }
        return ssh.first { [$0.host.destination.host, $0.host.destination.displayName, $0.host.label].contains { wanted.contains(AgentPeerGitRoute.normalizeIdentity($0)) } }
    }
    func sshMachine(routeNames names: [String]) -> SSHMachineSession? {
        let wanted = Set(names.map(AgentPeerGitRoute.normalizeIdentity).filter { !$0.isEmpty }); guard !wanted.isEmpty else { return nil }
        return ssh.first { [$0.host.destination.host, $0.host.destination.displayName].contains { wanted.contains(AgentPeerGitRoute.normalizeIdentity($0)) } }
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
