import CmuxNextAgentIntegrations
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextWakeups

extension AgentPaneCloudMachines {
    /// The App's answers to `cloudMachine.list` and `cloudMachine.mcpServers` for Cloud v2 webviews:
    /// returns the active team's Cloud v2 machines (``CloudV2MachineAPI``; unread: `complete: false`) along with the
    /// signed-in account's `team`, `teams`, `plan`, and `defaultSize`, and notifies panes on team switches.
    func wire(_ services: AppServices) {
        let classic = CloudClassicVMs(auth: services.cloud.auth, configuration: services.cloud.configuration)
        let session = CloudClassicAppWiring.sessionFactory(
            vms: classic, binary: services.cloud.binary, pathsRoot: services.cloud.paths.root,
            deviceFingerprint: { try await services.cloud.installID() }, deviceName: CloudService.deviceName,
            makeDaemon: { DaemonService(machineID: $0.id, echoesPlacementShift: true, mainWork: services.mainWork) },
            existing: { services.machines.classicSession($0) }, add: { services.machines.add($0) })
        self.classic = CloudClassicAppWiring.actions(
            vms: classic, session: session,
            op: { [weak services] method, params, requestID, auth in
                guard let services else { throw CancellationError() }
                return try await services.cloud.appOps(method, params, requestID, auth)
            },
            confirm: { title, body, button in
                await withCheckedContinuation { done in
                    CloudPresenter.confirm(title, body, button: button, identifier: "cloud.classic.move", in: services.windows.active?.window) { done.resume(returning: $0) }
                }
            },
            createWorkspace: { daemon in _ = try await services.windows.createWorkspace(on: daemon, into: services.windows.active?.state.id) }
        ).run
        let inventory: @MainActor () async -> Inventory = { [weak self, weak services] in
            guard let services, AgentPaneCloudEnvironmentsFlag.cloudReleased else { return Inventory(signedIn: false, loaded: false, machines: []) } // Cloud's release gate closed: no account, plan or machine
            await services.cloud.auth.awaitRestored()
            guard services.cloud.isSignedIn else { return Inventory(signedIn: false, loaded: false, machines: []) }
            services.cloud.auth.activeTeam.refreshIfOld(age: AgentPaneCloudMachines.teamsAge)
            let machines = CloudV2MachineAPI(auth: services.cloud.auth, configuration: services.cloud.configuration)
            async let read = try? machines.list() // beside the plan read, not after it
            async let readClassic = try? classic.list()
            async let migration = (try? await services.cloud.appOps("cloud.migration.status", .object([:]), nil, .script)).flatMap(CloudClassicMigrationStatus.init)
            let plan = await self?.planReads.read(account: services.cloud.account) {
                try await services.cloud.appOps("cloud.plan.get", .object([:]), nil, .script)
            } ?? .unknown
            let listed = await read
            let classicListed = await readClassic
            // Classic VMs are visible in NEXT only for the classic paid tiers.
            // Keep the list and migration status private for every other plan,
            // including NEXT-only plans, so an account cannot accidentally
            // expose a VM it cannot operate through the compatibility bridge.
            let classicInventory: (machines: [Machine], move: AgentPaneCloudMachines.ClassicMove?)
            if plan.includesClassicCloud {
                if let classicListed {
                    for vm in classicListed { _ = session(vm) }
                }
                classicInventory = CloudClassicMigrationStatus.inventory(classicListed ?? [], status: await migration)
            } else {
                classicInventory = (machines: [], move: nil)
            }
            return Inventory(
                signedIn: true,
                loaded: true,
                machines: (listed ?? []).map(Machine.init(v2:)) + classicInventory.machines,
                account: services.cloud.account,
                complete: listed != nil && classicListed != nil,
                team: TeamRowText.paneTeam(services.cloud.auth),
                teams: TeamRowText.paneTeams(services.cloud.auth),
                plan: plan,
                classicMove: classicInventory.move
            )
        }
        teamWatch = TeamRowText.follow(services.cloud.auth) { [weak self] in self?.publishTeamChange() }
        list = { await inventory() }
        freshList = { await inventory() }
        mcpServers = AgentPaneCloudMcpServers.reader(
            signedIn: { [weak services] in services?.cloud.isSignedIn == true },
            cli: { [weak services] in await services?.bundledCLI.resolve() },
            run: SettingsAgentIntegrations.run
        )
    }
}
