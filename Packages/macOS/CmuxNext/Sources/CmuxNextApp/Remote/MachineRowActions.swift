import AppKit
import CmuxNextActions
public import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextSidebar
import CmuxNextSettings
import CmuxNextRemote
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextPalette
public import CmuxNextServer

extension AcpmuxPersonLine: JoinedDialLine {}

/// The machine rows' actions: New Workspace on a joined Mac over the hub, and a joined machine's
/// Check, Rotate Credential and Revoke… in the registry.
@MainActor enum MachineRowActions {
    /// New Workspace on a joined Mac reached through the hub alone, over the app's acpmux, servers and registry.
    /// `newWorkspace` replaces its New Workspace (`cmux file open --machine` opens a page there instead).
    /// Make one for each dial: what it opens belongs to the account signed in now, also when another is by its end.
    static func signedInDial(_ services: AppServices, newWorkspace: (@MainActor (String) -> Bool)? = nil) -> SignedInMachineDial {
        let user = services.serverReach.user
        return SignedInMachineDial(
            line: { [weak services] in
                guard let services, let environment = QuitAgents.environment(services) else { return nil }
                return await AcpmuxPersonLine.open(environment, deadline: .seconds(30))
            },
            openRoute: { [weak services] in services?.serverReach.openSignedIn($0, peer: $1, socket: $2, for: user) },
            isConnected: { [weak services] id in
                guard let daemon = services?.machines.daemon(machine: id) else { return nil }
                if case .connected = daemon.store.connectionState { return true }
                return false
            },
            newWorkspace: newWorkspace ?? { [weak services] in
                services?.registry.perform("workspace.newOnMachine", invocation: ActionInvocation(arguments: ["machine": .string($0)])) ?? false
            })
    }

    /// `cmux file open --machine`'s machine and pane: the app's sessions, joined Macs and windows. `byPerson`: a
    /// person's own click or key; for any other run the person is asked before a Mac is dialed.
    static func fileOpener(_ services: AppServices, byPerson: Bool) -> MachineFileOpener<PaneController> {
        let machines = services.machines, windows = services.windows, daemon = { (id: String) in machines.daemon(machine: id) }
        return MachineFileOpener(
            connected: { (machines.ssh.map(\.machineID) + machines.servers(for: .find).map(\.machineID)).map { (id: $0, name: machines.machineName($0)) } },
            joined: { (services.joinedMachines.machines, services.serverReach.signedIn.joinedByMachine) }, refreshJoined: { await services.joinedMachines.refresh() },
            dial: { await signedInDial(services, newWorkspace: { _ in true }).open($0) },
            shownPane: { daemon($0)?.store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).compactMap { services.paneController(for: $0) }.first },
            newWorkspace: { id in
                guard let daemon = daemon(id) else { return false }
                return await windows.createWorkspace(on: daemon, into: windows.targetWindow(preferring: windows.active?.state.id)) != nil
            }, isLive: { daemon($0)?.connection != nil },
            mayDial: { if byPerson { true } else { await $0.askToOpen() } })
    }

    static func joinLine(_ params: [String: CmuxNextSettings.JSONValue], _ services: AppServices) async throws -> CmuxNextSettings.JSONValue {
        if let refusal = ControlError.policyRefusal("device.join_line", disabled: services.registry.disabledFeatures) { throw refusal }
        return await services.addDevice.automationJoinLine(params, over: services.windows.active?.window)
    }

    /// `machine.open {machine}` (an id, `joined:<id>` or a name): `{machine, name}` once it is
    /// connected, or why it is not (`consent.required` when that Mac's person has not allowed this one).
    static func openMachine(_ params: [String: CmuxNextSettings.JSONValue], _ services: AppServices) async throws -> CmuxNextSettings.JSONValue {
        if let refusal = ControlError.policyRefusal("machine.open", disabled: services.registry.disabledFeatures) { throw refusal }
        guard let name = params["machine"]?.stringValue, !name.isEmpty else { throw ControlError(code: "invalid_params", message: "machine is required") }
        switch await MachineRowActions.openMac(name, byPerson: false, services: services) {
        case .success(let id):
            return .object(["machine": .string(id), "name": .string(services.machines.machineName(id) ?? name)])
        case .failure(let refusal):
            throw ControlError(code: refusal.code, message: refusal.message ?? name)
        }
    }

    static func machineRows(_ services: AppServices) -> CmuxNextSettings.JSONValue {
        let rows = MachineSectionRow.rows(services.machines, health: services.machineHealth, joined: services.joinedMachines,
                                          signedIn: services.serverReach.signedIn.joinedByMachine), rules = SidebarBridgeRules()
        return ["machines": .array(rows.map { $0.automationJSON(linkState: rules.rowLink(connected: $0.isConnected, connecting: $0.isConnecting,
                                                                                         serverState: $0.serverState?.rawValue)?.rawValue) })]
    }

    /// Open on one of the person's Macs (its id, row id or name): its real session, as one group in
    /// this sidebar. Nothing is made there, and this window keeps showing what it shows.
    /// `byPerson`: as in ``fileOpener(_:byPerson:)``.
    static func openMac(_ name: String, byPerson: Bool, services: AppServices) async -> Result<String, MachineFileOpenRefusal> {
        guard !services.registry.disabledFeatures.contains(.remoteHosts) else { return .failure(.unreachable(name)) }
        let answer = await fileOpener(services, byPerson: byPerson).open(machine: name, macsOnly: true)
        if case .success(let id) = answer, let server = services.machines.server(id), server.reach.joinedMac != nil {
            RemoteGroupHandlers.markWhenNamed(server.daemon, doc: services.sidebarDoc)
        }
        return answer
    }

    /// The person's Macs with no session here yet, for the machine picker and the palette; this Mac is left out.
    static func openableMacs(_ services: AppServices) -> [PaletteTargetOption] {
        let opened = Set(services.serverReach.signedIn.joinedByMachine.values), own = ownHostName
        return services.joinedMachines.openOptions(opened: opened).filter { $0.subtitle.map(shortHost) != own }
    }

    private static var ownHostName: String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "" }
        return shortHost(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    private static func shortHost(_ name: String) -> String { name.lowercased().split(separator: ".").first.map(String.init) ?? "" }

    /// The root palette's "Open <Mac>" rows, for a typed name.
    static func bindOpenRows(_ services: AppServices) {
        services.palette.sources.extraProviders.append(AsyncPaletteProvider(id: "machines.open", showsItemsForEmptyQuery: false) { [weak services] in
            guard let services, services.registry.isAvailable("machine.reconnect") else { return [] }
            return openableMacs(services).map { mac in
                let key = "machines.open:\(mac.id)"
                return PaletteItem(id: key, title: mac.title, subtitle: mac.subtitle, symbol: mac.symbol, keywords: ["machine", "mac"],
                                   primary: PaletteCommand(id: "open", title: mac.title, symbol: "return", effect: .perform { [weak services] in
                                       _ = services?.registry.perform("machine.reconnect", invocation: ActionInvocation(target: ActionTargetRef(kind: .machine, id: mac.id), origin: .user))
                                   }), frecencyKey: key)
            }
        })
    }

    /// A joined machine's menu item. Revoke asks first; Rotate and Revoke read the list again after.
    static func perform(_ action: JoinedMachineAction, _ machine: JoinedMachine, rowID: String, services: AppServices) {
        let window = services.windows.active?.window
        switch action {
        case .check:
            services.addMachine.checkJoined(id: machine.id, name: machine.name, rowID: rowID, over: window)
        case .rotate:
            // task-owner: one rotate; ends with its list read.
            Task { await services.joinedMachines.perform(.rotate, machine.id) }
        case .revoke:
            let asked = JoinedMachineAction.revokePrompt(machine.name)
            let prompt = DestructiveConfirmation.Prompt(title: asked.title, body: asked.body, button: asked.button)
            DestructiveConfirmation.present(prompt, in: window, settings: services.settings) { confirmed in
                guard confirmed else { return }
                // task-owner: one revoke; ends with its list read.
                Task { await services.joinedMachines.perform(.revoke, machine.id) }
            }
        }
    }

    static func bindJoinedActions(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        bindOpenRows(services)
        bindJoinedActions(into: registry, store: { [weak services] in services?.joinedMachines },
                          labsOn: { true },
                          perform: { [weak services] action, machine, rowID in
                              guard let services else { return }
                              Self.perform(action, machine, rowID: rowID, services: services)
                          })
    }

    /// Binds Check, Rotate Credential and Revoke… on a joined machine (a `machine:` target that is a
    /// joined machine's id). They do nothing while `labsOn` says no (the app's is always on). A revoked
    /// machine's menu leaves out Rotate and Revoke; while a change runs on it they wait.
    static func bindJoinedActions(into registry: ActionRegistry, store: @escaping @MainActor () -> JoinedMachineStore?,
                                  labsOn: @escaping @MainActor () -> Bool,
                                  perform: @escaping @MainActor (JoinedMachineAction, JoinedMachine, String) -> Void) {
        let joined: @MainActor (ActionInvocation) -> JoinedMachine? = { invocation in
            guard let id = invocation.target?.id else { return nil }
            return store()?.machines.first { $0.id == id }
        }
        for action in JoinedMachineAction.allCases {
            let id = action.actionID
            // Check opens its checklist and Revoke its question on this turn; Rotate starts at once.
            // The platform's answers come later, through the store (the row's spinner and caption).
            registry.bindEffect(id, unavailable: { labsOn() ? nil : JoinedMachineAction.labsOff }, effect: { invocation in
                guard let machine = joined(invocation) else {
                    return .refused(RemoteStrings.unknownMachine(invocation.target?.id ?? ""))
                }
                perform(action, machine, invocation["row"]?.stringValue ?? JoinedMachine.healthID(machine.id))
                return .done
            })
            ActionTargetVisibility.hide(id, in: registry) { invocation in
                guard let machine = joined(invocation) else { return true }
                return !action.isAvailable(for: machine.state)
            }
            guard action != .check else { continue }
            ActionTargetReasons.set(id, in: registry) { invocation in
                guard let machine = joined(invocation), store()?.busy.contains(machine.id) == true else { return nil }
                return JoinedMachineAction.busy
            }
        }
    }
}
