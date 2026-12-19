import Testing
@testable import CmuxNextControl

/// New Simulator Pane became New Phone Pane (`pane new-phone`, 2026-12-18: a real iPhone shows in it too). A script or
/// an agent's note that still says `cmux pane new-simulator` runs the same action rather than "No CLI command".
@Suite struct RenamedCLIVerbTests {
    @Test func theOldPaneVerbStillRunsNewPhonePane() throws {
        let pane = ControlActionInfo(
            id: "palette.newSimulatorPane", title: "New Phone Pane", category: "pane", categoryTitle: "Panes",
            cliName: "pane new-phone", symbol: "iphone", keywords: [], shortcut: nil, shortcutConfig: nil,
            arguments: [ControlArgumentInfo(name: "device", title: "Phone", kind: .string, isRequired: false)],
            targets: ["pane"], requiresMask: 0, requires: [], isBound: true, isDebugOnly: false, mainMenu: "view"
        )
        let catalog = ControlCatalog(actions: [pane], debugActionsAvailable: false)
        #expect(catalog.resolveCLIName("pane new-phone")?.id == pane.id)
        #expect(catalog.resolveCLIName("pane  new-simulator")?.id == pane.id, "the old verb, as a CLI run sends it")
        #expect(catalog.resolve("pane new-simulator")?.id == pane.id)
        #expect(catalog.resolveCLIName("pane new-tablet") == nil)
    }
}
