import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextSidebar

extension SidebarBridge {
    /// An SSH machine's section header: the link's state first (offline,
    /// sign-in failed, unreachable, install needed, installing), then the
    /// daemon's connection and capability level.
    static func sshMachine(_ session: SSHMachineSession, machines: MachineRegistry) -> SidebarMachine {
        let compat = machines.compatibility(of: session.daemon), header = sshHeader(session, compatibility: compat), status = header?.status ?? .connecting
        let detail = header?.compatibilityDetail == true ? compat.map(CloudStrings.compatibility) : RemoteStrings.detail(session)
        let tooltip = sshTooltip(destination: session.host.destination, session: session.host.session, detail: detail)
        _ = session.personConnectPending // tracked here: the pass reruns when its "Connecting to…" row comes or goes
        return SidebarMachine(id: MachineID(session.machineID), name: session.host.label, kind: .ssh, status: status, detail: tooltip)
    }

    /// An ssh machine header's tooltip: the destination (with its cmux-tui session when not the
    /// default), then `detail`.
    static func sshTooltip(destination: SSHDestination, session: String, detail: String?) -> String {
        [destination.description + (session == RemoteSessionName.defaultName ? "" : " · " + session), detail]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func sshStatus(_ session: SSHMachineSession, compatibility: DaemonCompatibility?) -> SidebarMachine.Status {
        sshHeader(session, compatibility: compatibility)?.status ?? .connecting
    }

    /// The link's status, except a connected machine offered a newer cmux-tui says Update Available (`SidebarBridgeRules.sshStatus`).
    private static func sshHeader(_ session: SSHMachineSession, compatibility: DaemonCompatibility?) -> (status: SidebarMachine.Status, compatibilityDetail: Bool)? {
        let connected = if case .connected = session.daemon.store.connectionState { true } else { false }
        let link = session.linkStatus.sidebarStatus(startupFailed: session.daemonFailure != nil, daemonConnected: connected, compatibility: compatibility, retriesSpent: session.retriesSpent)
        return SidebarBridgeRules().sshStatus(link: link, updateOffered: session.updateOffered, compatibilityKnown: compatibility != nil)
    }
}
