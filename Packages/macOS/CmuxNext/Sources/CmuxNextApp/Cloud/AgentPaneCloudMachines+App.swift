import CmuxNextAgentIntegrations
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemonService

extension AgentPaneCloudMachines {
    /// The App's answers to `cloudMachine.list` and `cloudMachine.mcpServers` for Cloud v2 webviews:
    /// returns `machines: []` along with the signed-in account's `team`, `teams`, `plan`, and `defaultSize`,
    /// and notifies panes on team switches.
    func wire(_ services: AppServices) {
        let inventory: @MainActor () async -> Inventory = { [weak self, weak services] in
            guard let services, AgentPaneCloudEnvironmentsFlag.cloudReleased else { return Inventory(signedIn: false, loaded: false, machines: []) } // Cloud's release gate closed: no account, plan or machine
            await services.cloud.auth.awaitRestored()
            guard services.cloud.isSignedIn else { return Inventory(signedIn: false, loaded: false, machines: []) }
            services.cloud.auth.activeTeam.refreshIfOld(age: AgentPaneCloudMachines.teamsAge)
            let plan = await self?.planReads.read(account: services.cloud.account) {
                try await services.cloud.appOps("cloud.plan.get", .object([:]), nil, .script)
            } ?? .unknown
            return Inventory(
                signedIn: true,
                loaded: true,
                machines: [],
                account: services.cloud.account,
                complete: true,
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
