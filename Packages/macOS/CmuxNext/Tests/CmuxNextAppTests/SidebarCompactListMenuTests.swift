import AppKit
@testable import CmuxNextApp
import CmuxNextActions
import CmuxNextDesign
import CmuxNextSidebar
import Testing

/// Compact Workspace List is a checkable sidebar background action in every build.
/// It writes `sidebar.workspacesAsTabs`. Density choices are available through their cards.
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
        #expect(ids.contains("sidebar.compactList.toggle"))
        #expect(ids.isDisjoint(with: [
            "sidebar.density.compact",
            "sidebar.density.comfortable",
            "sidebar.density.expanded"
        ]))
    }

    @Test func compactListToggleIsOnByDefault() {
        #expect(SidebarTunables.workspacesAsTabs.defaultValue == false)
        #expect(SidebarSectionsPreferences.defaults.workspacesAsTabs == true)
    }
}
