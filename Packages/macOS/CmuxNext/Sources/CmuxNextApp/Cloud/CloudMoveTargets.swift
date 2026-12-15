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
        let onSSH = services.machines.ssh.first { session in
            session.machineID == machine || AgentTabStore.registryHost(of: session.daemon) == record.host
        }
        let isSSH = onSSH != nil
        return CloudMoveTargetRules.Chat(
            offered: false,
            started: record.session != nil, chief: record.host.hasPrefix(ChiefHomeAcpmux.hostPrefix), running: nil,
            // An SSH chat is handled by acpmux even though its host is not a Cloud registry host.
            elsewhere: registry || (!(machine.isEmpty || machine == MachineRegistry.localID) && !isSSH),
            backHome: false,
            machines: [],
            movedHere: false,
            session: record.session, onSsh: onSSH?.machineID, peer: record.session.flatMap { services.agentLanes.lane($0)?.peer },
            ssh: sshMachines(services))
    }

    /// The sidebar's SSH machines, then the acpmux peers Settings > Devices lists (`cmux setup machine`
    /// adds only the peer); Rust lists a machine named both ways once.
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
