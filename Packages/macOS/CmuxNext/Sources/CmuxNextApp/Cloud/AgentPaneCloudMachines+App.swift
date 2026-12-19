import CmuxNextAgentIntegrations
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemonService

extension AgentPaneCloudMachines {
    /// The App's answers to `cloudMachine.list` and `cloudMachine.mcpServers` for Cloud v2 webviews.
    /// The machine rows come from the same paged Cloud app-server projection as `cmux vm ls`.
    func wire(_ services: AppServices) {
        let inventory: @MainActor () async -> Inventory = { [weak self, weak services] in
            guard let services else { return Inventory(signedIn: false, loaded: false, machines: []) }
            return await AgentPaneCloudMachines.inventory(released: AgentPaneCloudEnvironmentsFlag.cloudReleased,
                restore: { await services.cloud.auth.awaitRestored() }, isSignedIn: { services.cloud.isSignedIn },
                refreshTeam: { services.cloud.auth.activeTeam.refreshIfOld(age: AgentPaneCloudMachines.teamsAge) },
                plan: { await self?.planReads.read(account: services.cloud.account) { try await services.cloud.appOps("cloud.plan.get", .object([:]), nil, .script) } ?? .unknown },
                account: { services.cloud.account }, team: { TeamRowText.paneTeam(services.cloud.auth) },
                teams: { TeamRowText.paneTeams(services.cloud.auth) },
                read: { try await CloudMachineListReader(appOp: services.cloud.appOps).read() },
                logError: { services.cloud.logger.error("machine list failed: \(String(describing: $0), privacy: .public)") })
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
