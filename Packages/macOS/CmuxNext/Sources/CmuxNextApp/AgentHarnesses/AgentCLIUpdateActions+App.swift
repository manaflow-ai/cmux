import CmuxNextAgentUpdates
import Foundation

extension AgentCLIUpdateActions {
    /// The module captures the owner route; the app supplies its daemons and strings.
    convenience init(services: AppServices) {
        self.init(daemons: .init(active: { [weak services] in services?.activeDaemon }, all: { [weak services] in services?.machines.daemons ?? [] },
                                 machine: { [weak services] in services?.machines.daemon(machine: $0) }),
                  unsupported: { AgentHarnessStrings.unsupported }, nothingToUpdate: { AgentHarnessStrings.nothingToUpdate },
                  stillUpdating: AgentHarnessStrings.stillUpdating, localMachine: MachineRegistry.localID)
    }
}

/// The agent CLI update actions' refusals (MiscHandlers table).
nonisolated enum AgentHarnessStrings {
    static var unsupported: String {
        text("handlers.agent.harness.unsupported", "This cmux cannot add or remove agents from the app. Use cmux harness add or cmux harness doctor in a terminal.")
    }

    static var nothingToUpdate: String {
        text("handlers.agent.harness.nothingToUpdate", "No agent CLI here has an update the app can run. Settings > Agents shows each one's update command.")
    }

    static func stillUpdating(_ cli: String) -> String {
        String(format: text("handlers.agent.harness.stillUpdating", "%@ is still updating. Wait for that update to finish, then try again."), cli)
    }

    private static func text(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
}
