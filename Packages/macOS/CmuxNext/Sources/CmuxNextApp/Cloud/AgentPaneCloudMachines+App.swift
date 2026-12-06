import CmuxNextActions; import CmuxNextAgentIntegrations
import CmuxNextAgentPane
import CmuxNextApps; import CmuxNextCloud
import CmuxNextDaemonService
import CmuxNextSettings

extension AgentPaneCloudMachines {
    /// The App's answers to `cloudMachine.*`: the signed-in account's machines (``CloudService``, never another user's or team's
    /// list), Open, Resume, Pause, Kill Machine and typing prewarm on one, run as the person's own; and each switch of team.
    func wire(_ services: AppServices) {
        let inventory: @MainActor (Duration, Bool) async -> Inventory = { [weak self, weak services] age, fresh in
            guard let services else { return Inventory(signedIn: false, loaded: false, machines: []) }; await services.cloud.auth.awaitRestored(); guard services.cloud.isSignedIn else { return Inventory(signedIn: false, loaded: false, machines: []) } // Never publish the provisional launch auth state.
            services.cloud.auth.activeTeam.refreshIfOld(age: AgentPaneCloudMachines.teamsAge)
            // A cold start shows the list last answered, marked last seen, with the read behind it (a fresh read waits for it; never the recovery list).
            if age != .zero, !services.cloud.hasLoadedCurrentMachines, let kept = await services.cloud.lastSeen.inventory(for: services.cloud.account, team: TeamRowText.paneTeam(services.cloud.auth), teams: TeamRowText.paneTeams(services.cloud.auth), fresh: fresh, refresh: { [weak services] in await services?.cloud.refresh() ?? false }) { return self?.planReads.carrying(kept, account: services.cloud.account) ?? kept }
            // Complete only when this read's own refresh landed (the recovery list), or the store holds a server answer
            // within `age` (the picker): a superseded or failed refresh leaves the earlier registry, so a machine absent may exist.
            let complete = age == .zero ? await services.cloud.refresh() : await services.cloud.refresh(ifOlderThan: age)
            guard services.cloud.isSignedIn, services.cloud.hasLoadedCurrentMachines,
                  age != .zero || (services.cloud.lastError == nil && services.cloud.unavailableReason == nil) else {
                return Inventory(signedIn: services.cloud.isSignedIn, loaded: false, machines: [], team: TeamRowText.paneTeam(services.cloud.auth), teams: TeamRowText.paneTeams(services.cloud.auth), plan: services.cloud.isSignedIn ? await self?.planReads.read(account: services.cloud.account) { try await services.cloud.appOps("cloud.plan.get", .object([:]), nil, .script) } ?? .unknown : .unknown) // the plan rides a list still loading too (RFD 0072 readback 46321542327)
            }
            let machines = services.machines.cloud.compactMap { session in session.effectiveStatus == .destroyed ? nil : Machine(id: session.machineID, name: session.machine.title, stage: session.stage.name, evictAt: session.machine.evictAt, size: Machine.Size(session.machine.size), cloudRegistryID: session.daemon.store.registryID ?? session.daemon.identity?.sessionID) }
            if complete { services.cloud.lastSeen.keep(machines, for: services.cloud.account) } // only a whole server answer
            return Inventory(signedIn: true, loaded: true, machines: machines, account: services.cloud.account, complete: complete, team: TeamRowText.paneTeam(services.cloud.auth), teams: TeamRowText.paneTeams(services.cloud.auth), plan: await self?.planReads.read(account: services.cloud.account) { try await services.cloud.appOps("cloud.plan.get", .object([:]), nil, .script) } ?? .unknown) // cloud.plan.get, else unknown
        }
        teamWatch = TeamRowText.follow(services.cloud.auth) { [weak self] in self?.publishTeamChange() }
        list = { await inventory(Self.listAge, false) }
        defaultMachineSize = { [weak services] in services?.settings.map { CloudNewWorkspaceSetting().defaultMachineSize(in: $0.snapshot.root).rawValue } } // the size menu's Default tag
        freshList = { await inventory(Self.listAge, true) }
        recoveryList = { await inventory(.zero, false) }
        mcpServers = AgentPaneCloudMcpServers.reader(signedIn: { [weak services] in services?.cloud.isSignedIn == true }, cli: { [weak services] in await services?.bundledCLI.resolve() }, run: SettingsAgentIntegrations.run) // the composer's Cloud options: MCP servers
        // The facts the typing prewarm and wake on intent (hidden `cloud.wakeOnIntent`) give their Rust rules.
        let facts: @MainActor (String) -> [String: Any] = { [weak services] id in guard let services else { return [:] }
            let cloud = services.cloud, status = services.machines.cloud.first(where: { $0.machineID == id })?.effectiveStatus, allowed = !services.registry.disabledFeatures.contains(.cloud) && cloud.mayCallCloud && cloud.unavailableReason == nil
            var facts: [String: Any] = ["enabled": CloudTunables.wakeOnIntent.value, "allowed": allowed && cloud.isSignedIn, "loaded": cloud.hasLoadedCurrentMachines, "readsWithoutWake": CloudTunables.openWithoutWake.value]
            if let status { facts["status"] = status.rawValue }
            return facts
        }
        // Whatever status the App last saw (it lags the platform's): `decide::prewarm`, AgentPaneCloudTypingPrewarm.
        let typing = AgentPaneCloudTypingPrewarm(port: .init(ask: { CloudHandlerRules().ask($0, $1) }, facts: facts,
            // Cloud v1 is off: Cloud is cloud-ts (2026-12-04). Typing in a draft wakes no v1 machine.
            resume: { [weak services] id in if CloudService.cloudV1Off { return }; try await services?.cloud.resumeMachine(id, origin: .script) },
            start: { [weak services] id in guard !CloudService.cloudV1Off, let cloud = services?.cloud else { return }; try await CloudMachinePower.run("cloud.machine.start", machine: id, origin: .script, ops: cloud.appOps) }))
        let wake = AgentPaneCloudWakeOnIntent(port: .init(ask: { CloudHandlerRules().ask($0, $1) }, facts: facts,
            resume: { id in await typing.start(id) }, pause: { [weak services] id in try? await services?.cloud.pauseMachine(id) }))
        wakeHint = { id, signal, version in await wake.hint(machine: id, signal: signal, version: version) }
        attach = { [weak services] id in wake.input(machine: id)
            guard let services else { return false }
            return await Self.recoveryAttach(
                refresh: { services.cloud.isSignedIn ? await services.cloud.refresh() : false },
                machine: {
                    guard services.cloud.isSignedIn, services.cloud.hasLoadedCurrentMachines,
                          let session = services.machines.session(id) else { return nil }
                    return (session.effectiveStatus, session.stageInput.daemonConnected)
                },
                resume: { services.machines.session(id)?.attach(origin: .user) },
                connect: { services.machines.session(id)?.retry() }
            )
        }
        open = { [weak services] id in wake.input(machine: id); return services.map { Self.perform("cloudOpenMachine", on: id, services: $0) { _ in true } } ?? false }
        resume = { [weak services] id in services.map { Self.perform("cloudResumeMachine", on: id, services: $0) { $0.effectiveStatus == .paused } } ?? false }
        pause = { [weak services] id in services.map { Self.perform("cloudPauseMachine", on: id, services: $0) { $0.effectiveStatus == .running } } ?? false }
        // Kill Machine is destructive: the registry confirms it first. Any state, `deleting` too (a stalled delete's retry).
        delete = { [weak services] id in services.map { Self.perform("cloudKillMachine", on: id, services: $0) { _ in true } } ?? false }
        // The rule is Rust's (`cloud_handler_prewarm`, cmux-cloud-handlers `decide::prewarm`); the skip log and the start are
        // AgentPaneCloudTypingPrewarm's.
        prewarm = { [weak services] id in guard services?.cloud.isSignedIn == true else { return false }; wake.input(machine: id); return await typing.typed(id) } // signed out: no wake, no prewarm
    }

    /// Runs `action` on machine `id` when it is one of the loaded list's and `allowed`; false otherwise.
    /// `machines.cloud` is the list ``CloudService/refresh()`` reconciled for the account signed in
    /// now (``CloudService/hasLoadedCurrentMachines``): the same rows `cloudMachine.list` answered.
    private static func perform(_ action: ActionID, on id: String, services: AppServices, allowed: (CloudMachineSession) -> Bool) -> Bool {
        guard services.cloud.isSignedIn, services.cloud.hasLoadedCurrentMachines,
              let session = services.machines.cloud.first(where: { $0.machineID == id }),
              session.effectiveStatus != .destroyed, allowed(session) else { return false }
        return services.registry.perform(action, invocation: ActionInvocation(target: ActionTargetRef(kind: .machine, id: id), origin: .user))
    }
}
