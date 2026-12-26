import CmuxNextActions
import CmuxNextControl
import CmuxNextSettings
import CmuxNextRemote
import CmuxNextServer
import CmuxNextSidebar

// `remote.machines`: every SSH machine with its route, link state, daemon
// state, capability level and workspaces (qualified `<machine>:workspace:N`).
// A short main-actor read of observable state; no network. `machine.list {refresh?}` and
// `device.join_line {open?, mint?, name?}`: the Machines section's rows and Add Device's join line
// (CmuxNextServer MachineAutomation); `refresh` (default true) reads `cmux machine list` once first.
// `machine.open {machine}`: Open on one of the person's Macs (`cmux device NAME open`).
extension AppControl {
    func registerRemoteMethods(_ services: AppServices) {
        service?.router.register([
            .mainActor("remote.machines") { _ in
                if let refusal = ControlError.policyRefusal("remote.machines", disabled: services.registry.disabledFeatures) { throw refusal }
                let rows = services.machines.ssh.map { s -> JSONValue in
                    let c = services.machines.compatibility(of: s.daemon), ws = s.daemon.store.workspaces.enumerated().map { ($1.id, "\(s.host.label):workspace:\($0 + 1)", $1.displayName) }
                    return RemoteSSHParams.machineRow(id: s.machineID, name: s.host.label, destination: s.host.destination.description, session: s.host.session, remoteBinary: s.host.remoteBinary, status: "\(SidebarBridge.sshStatus(s, compatibility: c))", link: "\(s.linkStatus)", detail: RemoteStrings.detail(s), autoConnect: s.autoConnect, sessionID: c?.sessionID, daemonVersion: c?.versionLabel, compatibility: c?.level.rawValue, missingFeatures: c?.missingOptional ?? [], workspaces: ws)
                }
                return .value(.object(["machines": .array(rows), "unavailable": services.ssh.unavailableReason.map(JSONValue.string) ?? .null]))
            },
            .mainActor("remote.ssh") { call in
                if let refusal = ControlError.policyRefusal("remote.connect", disabled: services.registry.disabledFeatures) { throw refusal }
                let req = try RemoteSSHParams.parse(call.params)
                let session: SSHMachineSession
                do { session = try services.ssh.connect(destination: req.destination, session: req.session, binary: req.binary, stateDir: req.stateDir, offerInstall: req.focus, byPerson: true) } catch let f as ActionFailure { throw ControlError(code: "unavailable", message: f.message) }
                if let name = req.name, session.host.label != name { session.host = session.host.named(name); services.ssh.rememberHost(session) }
                RemoteHandlers.showWhenConnected(session, AppActionContext(services: services), createNewWorkspace: req.newWorkspace, focus: req.focus)
                return .value(RemoteSSHParams.reply(machineID: session.machineID, name: session.host.label, destination: session.host.destination.description, status: "\(SidebarBridge.sshStatus(session, compatibility: services.machines.compatibility(of: session.daemon)))"))
            },
            .async("machine.list") { [weak services] call in
                guard let services else { return .null }
                if call.params["refresh"]?.boolValue ?? true { await services.joinedMachines.refresh() }
                return await Self.machineRows(services)
            }.withDeadline(.fixed(AddDeviceCard.automationDeadline)),
            .async("device.join_line") { [weak services] call in
                guard let services else { return .null }
                return try await Self.joinLine(call.params, services)
            }.withDeadline(.fixed(AddDeviceCard.automationDeadline)),
            .async("machine.open") { [weak services] call in
                guard let services else { return .null }
                return try await Self.openMachine(call.params, services)
            }.withDeadline(.fixed(AddDeviceCard.automationDeadline)),
        ])
    }

    @MainActor private static func joinLine(_ params: [String: JSONValue], _ services: AppServices) async throws -> JSONValue {
        if let refusal = ControlError.policyRefusal("device.join_line", disabled: services.registry.disabledFeatures) { throw refusal }
        return await services.addDevice.automationJoinLine(params, over: services.windows.active?.window)
    }

    /// `machine.open {machine}` (an id, `joined:<id>`, a name or a host name): `{machine, name}` once it is
    /// connected, or why it is not (`consent.required` when that Mac's person has not allowed this one).
    @MainActor static func openMachine(_ params: [String: JSONValue], _ services: AppServices) async throws -> JSONValue {
        if let refusal = ControlError.policyRefusal("machine.open", disabled: services.registry.disabledFeatures) { throw refusal }
        guard let name = params["machine"]?.stringValue, !name.isEmpty else { throw ControlError(code: "invalid_params", message: "machine is required") }
        switch await MachineRowActions.openMac(name, services: services) {
        case .success(let id):
            return .object(["machine": .string(id), "name": .string(services.machines.machineName(id) ?? name)])
        case .failure(let refusal):
            throw ControlError(code: refusal.code, message: refusal.message ?? name)
        }
    }

    @MainActor private static func machineRows(_ services: AppServices) -> JSONValue {
        let rows = MachineSectionRow.rows(services.machines, health: services.machineHealth, joined: services.joinedMachines,
                                          signedIn: services.serverReach.signedIn.joinedByMachine), rules = SidebarBridgeRules()
        return ["machines": .array(rows.map { $0.automationJSON(linkState: rules.rowLink(connected: $0.isConnected, connecting: $0.isConnecting,
                                                                                         serverState: $0.serverState?.rawValue)?.rawValue) })]
    }
}
