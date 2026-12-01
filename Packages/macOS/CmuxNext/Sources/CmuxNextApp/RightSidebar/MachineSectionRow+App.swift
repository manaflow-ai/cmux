import CmuxNextServer

/// Main actor: it reads the machine registry and each daemon's store.
@MainActor
extension MachineSectionRow {
    static func rows(_ machines: MachineRegistry, health: MachineHealthStore, joined: JoinedMachineStore? = nil,
                     signedIn: [String: String] = [:]) -> [MachineSectionRow] {
        let all = (joined?.machines ?? []).filter { $0.state != .revoked }
        let byPeer = Dictionary(all.compactMap { machine in machine.meshPeerId.map { ($0, machine) } }, uniquingKeysWith: { first, _ in first })
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let live = machines.daemons.filter { signedIn[$0.machineID].map { byID[$0] != nil } ?? true }.map { daemon in
            let state = daemon.store.connectionState
            let connected = if case .connected = state { daemon.connection != nil } else { false }
            let connecting = state == .connecting
            let name = daemon.isLocal ? RightSidebarStrings.thisMac : machines.machineName(daemon.machineID) ?? daemon.machineID
            let report = health.reports[daemon.machineID]
            let ssh = machines.sshSession(daemon.machineID)
            let failed = ssh.map { $0.linkStatus.needsRecovery || $0.daemonFailure != nil } ?? false
            let failure = ssh.flatMap { failed ? RemoteStrings.sshError($0) : nil }
            return MachineSectionRow(id: daemon.machineID, name: name, isConnected: connected, isLocal: daemon.isLocal,
                                     kind: signedIn[daemon.machineID] != nil ? .joined : .linked(isLocal: daemon.isLocal, hasCloud: false, hasSSH: ssh != nil),
                                     isConnecting: connecting, failed: failed, failure: failure,
                                     serverState: nil,
                                     health: report?.health, healthStep: report?.worstStep?.step,
                                     joined: daemon.isLocal ? nil : byPeer[daemon.machineID] ?? signedIn[daemon.machineID].flatMap { byID[$0] },
                                     symbol: daemon.store.identity?.machineSymbol)
        }
        let known = Set(machines.daemons.filter { !$0.isLocal }.map(\.machineID))
        let opened = Set(signedIn.filter { known.contains($0.key) }.values)
        let mesh = all.filter { ($0.meshPeerId.map { !known.contains($0) } ?? true) && !opened.contains($0.id) }
            .map { MachineSectionRow.joined($0, health: health.reports[JoinedMachine.healthID($0.id)]) }
        return (ServerTunables.machinesFixture.value ? live + fixtures : live) + mesh
    }
}
