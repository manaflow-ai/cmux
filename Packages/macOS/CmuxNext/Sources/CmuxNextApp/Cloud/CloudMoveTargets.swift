import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextServer
import CmuxNextTabs

@MainActor
enum CloudMoveTargets {
    static func chat(for key: AgentTabKey, services: AppServices) -> CloudMoveTargetRules.Chat? {
        guard var record = services.agentTabs.record(for: key)?.record else { return nil }
        record.session = record.session ?? services.agentTabs.sessions[key]; return chat(record: record, machine: key.machine, services: services)
    }
    static func chat(record: AgentSessionRef?, machine: String, services: AppServices) -> CloudMoveTargetRules.Chat? {
        guard let record else { return nil }
        let onSSH = services.machines.ssh.first { $0.machineID == machine || AgentTabStore.registryHost(of: $0.daemon) == record.host }
        let elsewhere = record.host.hasPrefix(MachineRegistry.registryHostPrefix) || (!(machine.isEmpty || machine == MachineRegistry.localID) && onSSH == nil)
        return CloudMoveTargetRules.Chat(
            offered: false, started: record.session != nil, chief: record.host.hasPrefix(ChiefHomeAcpmux.hostPrefix), running: nil,
            elsewhere: elsewhere, backHome: false, machines: [], movedHere: false,
            session: record.session, onSsh: onSSH?.machineID, peer: record.session.flatMap { services.agentLanes.lane($0)?.peer }, ssh: sshMachines(services))
    }
    nonisolated static func peerStates(_ peers: [AcpmuxPeerList.Peer]) -> [CloudMoveTargetRules.PeerState] {
        peers.map { .init(name: $0.name, url: $0.url ?? "", connected: $0.connected, state: $0.state, link: $0.link, leased: $0.leased, cloudRegistryID: $0.cloudRegistryID) }
    }
    static func activeChats(in tabs: [TabModel], services: AppServices) -> [(tab: TabModel, item: SSHChatBatchMove.Item)] {
        tabs.compactMap { tab in
            let key = services.agentTabs.tabKey(of: tab)
            guard let chat = chat(for: key, services: services), chat.started, !chat.chief else { return nil }
            return (tab, SSHChatBatchMove.Item(id: key.key, title: tab.titleText, chat: chat))
        }
    }
    private static func sshMachines(_ services: AppServices) -> [CloudMoveTargetRules.SSHMachine] {
        let sidebar = services.machines.ssh.map { s in
            CloudMoveTargetRules.SSHMachine(id: s.machineID, title: services.machines.machineName(s.machineID) ?? s.host.label, online: s.linkStatus == .connected, names: [s.host.destination.host, s.host.destination.displayName, s.host.label])
        }
        return sidebar + (services.devices.listing?.devices ?? []).filter { $0.id.hasPrefix(DeviceDirectory.peerPrefix) }.map { CloudMoveTargetRules.SSHMachine(id: $0.id, title: $0.name, online: $0.state == "connected", names: [$0.name]) }
    }
}
