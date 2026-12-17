import AppKit
@testable import CmuxNextApp
import CmuxNextActions
import CmuxNextDesign
import CmuxNextSidebar
import Testing

/// Compact Workspace List is a checkable sidebar background action in every build.
/// It writes `sidebar.workspacesAsTabs`. The density choices left this menu for their cards (#50116);
/// the palette and Settings keep every one.
@MainActor
@Suite(.serialized)
struct SidebarCompactListMenuTests {
    @Test func compactListIsASidebarViewActionInEveryBuild() throws {
        let descriptor = try #require(ActionCatalog.all.first { $0.id.rawValue == "sidebar.compactList.toggle" })
        #expect(!descriptor.isDebugOnly)
        #expect(descriptor.surfacePlan.cli == .exempt(.guiOnly))
        #expect(descriptor.surfacePlan.contextMenus.contains { $0.context == .sidebarBackground && $0.folder == .options })
    }

    @Test func sidebarViewKeepsCompactListSeparateFromDensityCards() {
        let ids = Set(ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: .sidebarBackground)).map(\.rawValue))
        #expect(ids.contains("sidebar.compactList.toggle"), "the sidebar menu has no compact list toggle")
        #expect(ids.isDisjoint(with: ["sidebar.density.compact", "sidebar.density.comfortable", "sidebar.density.expanded"]),
                "the sidebar's background menu leaves the densities to their cards (#50116)")
    }

    @Test func compactListToggleIsOnByDefault() {
        #expect(SidebarTunables.workspacesAsTabs.defaultValue == false)
        #expect(SidebarSectionsPreferences.defaults.workspacesAsTabs == true)
    }
}
