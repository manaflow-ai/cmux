import CmuxNextAgentIntegrations
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemonService

extension AgentPaneCloudMachines {
    /// The App's answers to `cloudMachine.list` and `cloudMachine.mcpServers` for Cloud v2 webviews:
    /// returns the person's Cloud v2 machines of the active team (``CloudV2MachineAPI``, each row with its
    /// ``AgentPaneCloudMachines/Provider``) along with the signed-in account's `team`, `teams`, `plan`, and
    /// `defaultSize`, and notifies panes on team switches. A list that could not be read is empty and `complete: false`.
    func wire(_ services: AppServices) {
        let inventory: @MainActor () async -> Inventory = { [weak self, weak services] in
            guard let services, AgentPaneCloudEnvironmentsFlag.cloudReleased else { return Inventory(signedIn: false, loaded: false, machines: []) } // Cloud's release gate closed: no account, plan or machine
            await services.cloud.auth.awaitRestored()
            guard services.cloud.isSignedIn else { return Inventory(signedIn: false, loaded: false, machines: []) }
            services.cloud.auth.activeTeam.refreshIfOld(age: AgentPaneCloudMachines.teamsAge)
            // The machines are read beside the plan, not after it.
            let machines = services.cloud.v2Machines
            async let read = try? machines.list()
            let plan = await self?.planReads.read(account: services.cloud.account) {
                try await services.cloud.appOps("cloud.plan.get", .object([:]), nil, .script)
            } ?? .unknown
            let listed = await read
            return Inventory(
                signedIn: true,
                loaded: true,
                machines: (listed ?? []).map(Machine.init(v2:)),
                account: services.cloud.account,
                complete: listed != nil,
                team: TeamRowText.paneTeam(services.cloud.auth),
                teams: TeamRowText.paneTeams(services.cloud.auth),
                plan: plan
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

extension AgentPaneCloudMachines.Machine {
    /// A Cloud v2 machine as a row of the list: its stage in the list's words, its size's shape.
    init(v2 machine: CloudV2Machine) {
        let shape = machine.shape
        self.init(id: machine.id, name: machine.name, stage: machine.stage ?? "failed",
                  size: shape.map { Size(cpu: $0.cpu, memoryMb: $0.memoryMb, diskMb: $0.diskMb) }, provider: .cloudV2)
    }
}
