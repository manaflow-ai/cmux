import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite(.serialized) struct SidebarLivePlaygroundTests {
    @Test func hostsRealLightAndDarkSidebarsWithInteractiveSamples() {
        let view = SidebarLivePlaygroundView(design: .shared, themes: SidebarStatesPlaygroundThemes(colors: [:]), onOpenMatrix: {})
        #expect(view.panes.map(\.appearanceKind) == [.light, .dark])
        #expect(view.panes[0].appearance?.name == .aqua)
        #expect(view.panes[1].appearance?.name == .darkAqua)
        let sidebar = view.panes[0].sidebar
        #expect(sidebar.model.activeWorkspaceID == WorkspaceID("sp-busy-unread-sel"))
        #expect(sidebar.model.group(GroupID("sp-sessions"))?.workspaces.count == 3)
        #expect(sidebar.model.itemInfo[LayoutItemID("sp_pin_busy")]?.unreadDot == true)
        sidebar.model.send(.select(SidebarStatesPlaygroundFixture.idle))
        #expect(sidebar.model.activeWorkspaceID == SidebarStatesPlaygroundFixture.idle)
        sidebar.model.send(.toggleCollapse(.group(GroupID("sp-sessions"))))
        #expect(sidebar.model.group(GroupID("sp-sessions"))?.isCollapsed == true)
    }
}
