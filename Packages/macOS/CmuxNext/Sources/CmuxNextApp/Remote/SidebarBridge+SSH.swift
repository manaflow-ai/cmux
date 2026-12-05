import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextSidebar

extension SidebarBridge {
    /// An SSH machine's section header: the link's state first (offline,
    /// sign-in failed, unreachable, install needed, installing), then the
    /// daemon's connection and capability level, like a Cloud machine.
    static func sshMachine(_ session: SSHMachineSession, machines: MachineRegistry) -> SidebarMachine {
        let compat = machines.compatibility(of: session.daemon), header = sshHeader(session, compatibility: compat), status = header?.status ?? .connecting
        let detail = header?.compatibilityDetail == true ? compat.map(CloudStrings.compatibility) : RemoteStrings.detail(session)
        let tooltip = sshTooltip(destination: session.host.destination, session: session.host.session, detail: detail, updates: machines.updates)
        _ = session.personConnectPending // tracked here: the pass reruns when its "Connecting to…" row comes or goes
        return SidebarMachine(id: MachineID(session.machineID), name: session.host.label, kind: .ssh, status: status, detail: tooltip)
    }

    /// The header the sidebar draws for machine `machineID` (a Cloud machine, an SSH host or a paired server), built
    /// by the functions `sections` uses: the one read of a machine's link state, for the sidebar and the agent pane's
    /// composer strip (``AgentPaneMachineLink``). Nil for this Mac and a machine the app does not know.
    static func machineHeader(_ machineID: String, in machines: MachineRegistry) -> SidebarMachine? {
        if let cloud = machines.session(machineID) {
            return CloudCreationRows.machine(cloud, compatibility: machines.compatibility(of: cloud.daemon), limits: machines.cloudLimits, updates: machines.updates)
        }
        if let ssh = machines.sshSession(machineID) { return sshMachine(ssh, machines: machines) }
        return machines.server(machineID)?.sidebarMachine(machines: machines)
    }

    /// The machine whose link an agent pane's composer strip shows: the remote daemon the tab lives on, else the
    /// Cloud machine its chat runs on through this Mac's acpmux (the session's lane `peer`, a Cloud machine's
    /// title). A Cloud chat started from New Tab sits in a workspace of this Mac, so without the peer its pane got
    /// no link: the page never read its machine as `paused`, so typing and focus never woke it and a send never
    /// queued under "Waking the machine…" (cloudWake.ts); it went to acpmux, which refused it while the machine slept.
    /// This Mac's acpmux lists a peer's sessions only while the peer is up, so the machine a lane named is kept
    /// (`remember`) and read back (`remembered`) once the machine sleeps and its lane is gone.
    static func paneMachine(remote: String?, session: String?, peer: (String) -> String?, cloudMachine: (String) -> String?,
                            remembered: (String) -> String?, remember: (String, String) -> Void) -> String? {
        if let remote { return remote }
        guard let session else { return nil }
        if let machine = peer(session).flatMap(cloudMachine) {
            remember(session, machine)
            return machine
        }
        return remembered(session)
    }

    /// Machine `machineID`'s link for an agent pane's composer strip: the header's same word (a link on its way reads connected), its own status and a Cloud failure (cmux#74023).
    static func paneLink(_ machineID: String, in machines: MachineRegistry) -> AgentPaneMachineLink.State? {
        machineHeader(machineID, in: machines).map {
            let status: SidebarMachine.Status = SidebarPlaceholderGrace.isOnItsWay($0.status) ? .connected : $0.status
            return AgentPaneMachineLink.State(machine: machineID, link: status.linkState.rawValue, words: status.words, status: $0.status.rawValue, detail: machines.session(machineID)?.stage.failure)
        }
    }

    /// What a chat that needs machine `machineID` finds its link doing: only a link that dropped
    /// or never came up reconnects on use (``MachineLinkState/reconnectsOnUse(_:)``), never an SSH session in use (G5).
    static func paneUse(_ machineID: String, in machines: MachineRegistry) -> AgentPaneMachineLink.Use {
        switch SidebarBridgeRules().paneUse(waitsForUser: machines.sshSession(machineID)?.waitsForUser == true, header: machineHeader(machineID, in: machines)?.status) {
        case "up": .up
        case "coming": .coming
        case "down": .down
        default: .stuck
        }
    }

    /// An ssh machine header's tooltip: the destination (with its cmux-tui session when not the
    /// default), then `detail`, then the machine's daemon update line (`updates`, the app's board). One
    /// place for the live header and `debug.daemon_update`'s fixture.
    static func sshTooltip(destination: SSHDestination, session: String, detail: String?, updates: DaemonUpdateBoard) -> String {
        [destination.description + (session == RemoteSessionName.defaultName ? "" : " · " + session), detail,
         updates.detail(sshHost: destination.host)]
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
