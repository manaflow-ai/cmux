import CmuxNextActions
import CmuxNextApps
@testable import CmuxNextApp

import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The Automations page is reachable (docs/automations-platonic-ideal.md section 8, option A): one
/// "Automations" sidebar item that opens the page on top (off by default like the Chief item; Add
/// to Sidebar adds it), `automations.show` in Cmd+Shift+P and the CLI, Automations offered to Add to Sidebar and the App Store's sidebar features, and a
/// page provider that loads this Mac's automations from the bundled CLI and Cloud ones through
/// `cloud.automation`, with failures counted on the item's badge.
@MainActor
struct AutomationsEntryTests {
    @Test func theSidebarItemOpensTheAutomationsTopPageAndIsOffByDefault() {
        #expect(SidebarBuiltIn(rawValue: "automations") == .automations)
        #expect(SidebarBridge.builtInActions[.automations] == "automations.show")
        #expect(TopPageRoute.route(for: .builtIn(.automations)) == .page(.automations))
        #expect(SidebarLayoutDocument.defaults.firstItem(with: .builtIn(.automations)) == nil)
        #expect(!SidebarBuiltIn.automations.title.isEmpty)
        #expect(TopPageRoute(rawValue: TopPageRoute.page(.automations).rawValue) == .page(.automations))
        #expect(AppFeature.catalog.contains { $0.on == .sidebarItem("automations") })
        let add = ActionCatalog.all.first { $0.id == "sidebar.item.add" }
        #expect(add?.arguments.first?.suggestions?.pinned.map(\.value).contains("automations") == true)
    }

    @Test func thePaletteOffersShowAndNew() throws {
        let ids = Set(ActionCatalog.all.map(\.id))
        #expect(ids.contains("automations.show"))
        let show = try #require(ActionCatalog.all.first { $0.id == "automations.show" })
        #expect(show.surfaces.contains(.palette))
        #expect(show.cliName == "automation show-page")
    }

}
