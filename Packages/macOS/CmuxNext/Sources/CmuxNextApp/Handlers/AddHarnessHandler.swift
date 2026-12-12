import CmuxNextActions

/// Integrate a Harness… / Add New Harness…: opens Settings > Models (`#/settings/models`).
enum AddHarnessHandler {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("palette.addHarness", run: { invocation in
            try context.services.settingsWindow.show(section: nil, focus: invocation.allowsViewChange, route: "#/settings/models")
        })
    }
}

enum AddHarnessStrings {
    static var needsFocus: String {
        String(localized: "handlers.agent.addHarness.needsFocus",
               defaultValue: "Add Harness… opens the Harnesses page from the palette or the menu. Automation runs cmux harness guide instead.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
}
