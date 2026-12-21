import AppKit
@testable import CmuxNextApp
import CmuxNextActions
import CmuxNextDesign
import CmuxNextSidebar
import Testing

/// The palette keeps the workspace list toggle. The sidebar background menu omits it and the density choices.
@MainActor
@Suite(.serialized)
struct SidebarCompactListMenuTests {
    @Test func compactListStaysInThePaletteInEveryBuild() throws {
        let descriptor = try #require(ActionCatalog.all.first { $0.id.rawValue == "sidebar.compactList.toggle" })
        #expect(!descriptor.isDebugOnly)
        #expect(descriptor.surfacePlan.cli == .exempt(.guiOnly))
        #expect(descriptor.surfacePlan.palette.isOffered)
    }

    @Test func sidebarMenuOmitsCompactListAndDensityChoices() {
        let ids = Set(ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: .sidebarBackground)).map(\.rawValue))
        #expect(!ids.contains("sidebar.compactList.toggle"))
        #expect(ids.isDisjoint(with: ["sidebar.density.compact", "sidebar.density.comfortable", "sidebar.density.expanded"]),
                "the sidebar's background menu leaves the densities to their cards (#50116)")
    }

    @Test func compactListToggleIsOffByDefault() {
        #expect(SidebarTunables.workspacesAsTabs.defaultValue == false)
        #expect(SidebarSectionsPreferences.defaults.workspacesAsTabs == false)
    }
}
