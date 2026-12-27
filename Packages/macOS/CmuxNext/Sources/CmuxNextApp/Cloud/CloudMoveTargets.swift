import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextServer

/// Where a started chat's Move to… can take it (SSH machines and acpmux peers via ``SSHChatMoveRun``).
@MainActor
enum CloudMoveTargets {
    /// What the rule reads of the chat whose tab names `record`, on the daemon of `machine`.
    static func chat(record: AgentSessionRef?, machine: String, services: AppServices) -> CloudMoveTargetRules.Chat? {
        guard let record else { return nil }
        let registry = record.host.hasPrefix(MachineRegistry.registryHostPrefix)
        let onSSH = services.machines.ssh.first { $0.machineID == machine || AgentTabStore.registryHost(of: $0.daemon) == record.host }
        return CloudMoveTargetRules.Chat(
            offered: false, started: record.session != nil, chief: record.host.hasPrefix(ChiefHomeAcpmux.hostPrefix), running: nil,
            // An SSH chat is handled by acpmux even though its host is not a Cloud registry host.
            elsewhere: registry || (!(machine.isEmpty || machine == MachineRegistry.localID) && onSSH == nil),
            backHome: false, machines: [], movedHere: false, session: record.session, onSsh: onSSH?.machineID,
            peer: record.session.flatMap { services.agentLanes.lane($0)?.peer }, ssh: sshMachines(services))
    }

    nonisolated static func peerStates(_ peers: [AcpmuxPeerList.Peer]) -> [CloudMoveTargetRules.PeerState] {
        peers.map { .init(name: $0.name, url: $0.url ?? "", connected: $0.connected, state: $0.state, link: $0.link, leased: $0.leased, cloudRegistryID: $0.cloudRegistryID) }
    }

    static func activeChats(in tabs: [TabModel], services: AppServices) -> [(tab: TabModel, item: SSHChatBatchMove.Item)] {
        tabs.compactMap { tab in
            let key = services.agentTabs.tabKey(of: tab)
            guard var record = services.agentTabs.record(for: key)?.record else { return nil }
            record.session = record.session ?? services.agentTabs.sessions[key]
            guard record.session != nil, let chat = chat(record: record, machine: key.machine, services: services), chat.started, !chat.chief else { return nil }
            return (tab, SSHChatBatchMove.Item(id: key.key, title: tab.titleText, chat: chat))
        }
    }

    private static func sshMachines(_ services: AppServices) -> [CloudMoveTargetRules.SSHMachine] {
        let sidebar = services.machines.ssh.map { session in
            CloudMoveTargetRules.SSHMachine(id: session.machineID, title: services.machines.machineName(session.machineID) ?? session.host.label,
                                            online: session.linkStatus == .connected,
                                            names: [session.host.destination.host, session.host.destination.displayName, session.host.label])
        }
        let peers = (services.devices.listing?.devices ?? []).filter { $0.id.hasPrefix(DeviceDirectory.peerPrefix) }.map {
            CloudMoveTargetRules.SSHMachine(id: $0.id, title: $0.name, online: $0.state == "connected", names: [$0.name])
        }
        return sidebar + peers
    }
}
