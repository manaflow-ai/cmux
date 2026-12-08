import CmuxNextActions
import CmuxNextAgentPane

/// Integrate a Harness… / Add New Harness… (BRING-YOUR-OWN-HARNESS): the palette and the File menu
/// run this action. It opens Settings > Models (`#/settings/models`) directly so model providers and
/// harnesses are configured in one place.
enum AddHarnessHandler {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("palette.addHarness", run: { invocation in
            try context.services.settingsWindow.show(section: nil, focus: invocation.allowsViewChange, route: "#/settings/models")
        })
    }

    /// Kept for source compatibility; previously seeded an agent tab on the legacy Harnesses page.
    static var seed: AgentPaneSeed { AgentPaneSeed(showsHarnesses: true) }
}

enum AddHarnessStrings {
    static var needsFocus: String {
        String(localized: "handlers.agent.addHarness.needsFocus",
               defaultValue: "Add Harness… opens the Harnesses page from the palette or the menu. Automation runs cmux harness guide instead.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
}
