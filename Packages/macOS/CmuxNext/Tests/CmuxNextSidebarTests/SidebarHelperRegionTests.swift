import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A helper app's sidebar (`SidebarRegionReplacement`, `helper:PATH` in `sidebar.workspaceListApp`) draws the
/// region from the Chief entry down to the last workspace row, and nothing outside it, only while it draws. In
/// every other case (none chosen, still starting, not added, not responding, crashed, quit, edit mode) cmux's
/// own sidebar shows, unchanged.
@MainActor @Suite struct SidebarHelperRegionTests {
    final class FakeHelper: SidebarRegionReplacement {
        var view: NSView? = NSView() { didSet { onChange?() } }
        var isDrawn = false { didSet { onChange?() } }
        var onChange: (() -> Void)?
        var released = false
        func release() { released = true }
    }

    final class Provider: SidebarAppSectionProvider {
        var helper: FakeHelper?
        var onContentChange: (() -> Void)?
        var helperRegion: HelperRegion? { helper }
        func title(for contribution: String) -> String? { nil }
        func makeView(for contribution: String) -> NSView? { nil }
        func preferredHeight(for contribution: String, width: CGFloat) -> CGFloat { 0 }
    }

    final class FakeList: SidebarCustomContent {
        let view = NSView()
        var isReady = true
        var errorText: String?
        var onChange: (() -> Void)?
        func preferredHeight(width: CGFloat) -> CGFloat { 0 }
        func release() {}
    }

    final class FakeListReplacement: SidebarListReplacement {
        var content: (any SidebarCustomContent)?
        var onContentChange: (() -> Void)?
        init(_ content: any SidebarCustomContent) { self.content = content }
        func release() {}
    }

    private func sidebar(_ helper: FakeHelper?, width: CGFloat = 260) -> (SidebarView, Provider) {
        let sidebar = SidebarView(model: SidebarModel(sections: []), design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: width, height: 600)
        let provider = Provider()
        provider.helper = helper
        sidebar.appSections = provider
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, provider)
    }

    private func draw(_ sidebar: SidebarView) {
        sidebar.needsLayout = true
        sidebar.layoutSubtreeIfNeeded()
    }

    private var region: SidebarRegionSwap.Type { SidebarRegionSwap.self }

    @Test func withNoHelperChosenCmuxsOwnSidebarDraws() {
        let (sidebar, _) = sidebar(nil)
        #expect(sidebar.listSwap.region.mounted == nil)
        #expect(!sidebar.listSwap.region.isDrawn)
        #expect(!sidebar.edgeFade.isHidden)
        #expect(!sidebar.aboveFade.isHidden)
    }

    @Test func aStartingHelpersViewWaitsInTheRegionHiddenWhileCmuxsSidebarShows() throws {
        let helper = FakeHelper()
        let (sidebar, _) = sidebar(helper)
        let view = try #require(helper.view)
        // In the region from its start, so the helper learns the size it draws for; hidden, so nothing of it shows.
        #expect(view.superview === sidebar)
        #expect(view.isHidden)
        #expect(view.frame == region.region(above: sidebar.aboveFade.frame, list: sidebar.edgeFade.frame, trayRoom: 0))
        #expect(!sidebar.edgeFade.isHidden)
        #expect(!sidebar.aboveFade.isHidden)
        #expect(!sidebar.listSwap.region.isDrawn)
    }

    @Test func aDrawnHelperTakesTheRegionFromTheChiefEntryToTheLastWorkspaceRow() throws {
        let helper = FakeHelper()
        let (sidebar, _) = sidebar(helper)
        helper.isDrawn = true
        draw(sidebar)
        let view = try #require(helper.view)
        #expect(!view.isHidden)
        #expect(sidebar.edgeFade.isHidden)
        #expect(sidebar.aboveFade.isHidden)
        #expect(sidebar.aboveLine.isHidden)
        // The region: the band above the list and the list, the sidebar's full width.
        #expect(view.frame.minY == sidebar.aboveFade.frame.minY)
        #expect(view.frame.maxY == sidebar.edgeFade.frame.maxY)
        #expect(view.frame.width == sidebar.bounds.width)
        // Nothing outside it: the titlebar row above, the band below the list, the cards' slot and the footer below.
        #expect(view.frame.minY >= sidebar.titlebarHeight)
        #expect(!view.frame.intersects(sidebar.newButton.frame))
        #expect(view.frame.maxY <= sidebar.belowFade.frame.minY)
        #expect(view.frame.maxY <= sidebar.footer.frame.minY)
        #expect(!view.frame.intersects(sidebar.footerRegion.frame))
    }

    @Test func theRegionFollowsTheSidebarsWidthAndHeight() throws {
        let helper = FakeHelper()
        helper.isDrawn = true
        for width: CGFloat in [160, 208, 360] {
            let (sidebar, _) = sidebar(helper, width: width)
            let view = try #require(helper.view)
            #expect(view.frame.width == width)
            let before = view.frame
            sidebar.setFrameSize(NSSize(width: width, height: 420))
            draw(sidebar)
            #expect(view.frame.width == width)
            #expect(view.frame.height < before.height)
            #expect(view.frame.maxY == sidebar.edgeFade.frame.maxY)
        }
    }

    @Test func theRegionEndsAboveTheNeedsYouTray() {
        let above = NSRect(x: 0, y: 40, width: 240, height: 60), list = NSRect(x: 0, y: 100, width: 240, height: 400)
        #expect(region.region(above: above, list: list, trayRoom: 0) == NSRect(x: 0, y: 40, width: 240, height: 460))
        let room = region.trayRoom(trayHeight: 44)
        #expect(room == 44 + 2 * Metrics.space2)
        #expect(region.region(above: above, list: list, trayRoom: room).maxY == list.maxY - room)
        #expect(region.trayRoom(trayHeight: 0) == 0)
        // A tray taller than the region leaves nothing, never a negative height.
        #expect(region.region(above: above, list: list, trayRoom: 900).height == 0)
    }

    @Test func eachStateInWhichTheHelperDoesNotDrawShowsCmuxsOwnSidebar() throws {
        let helper = FakeHelper()
        let (sidebar, _) = sidebar(helper)
        let view = try #require(helper.view)
        // Starting, then drawn, then any state that is not drawn (not responding, crashed, quit, blocked), then drawn again.
        for drawn in [true, false, true, false] {
            helper.isDrawn = drawn
            draw(sidebar)
            #expect(view.isHidden == !drawn)
            #expect(sidebar.edgeFade.isHidden == drawn)
            #expect(sidebar.aboveFade.isHidden == drawn)
            #expect(sidebar.listSwap.region.isDrawn == drawn)
        }
    }

    @Test func aHelperChangeLaysTheSidebarOutAgain() {
        let helper = FakeHelper()
        let (sidebar, _) = sidebar(helper)
        // No layout is asked for here: the helper's own change must ask.
        helper.isDrawn = true
        #expect(sidebar.needsLayout)
        sidebar.layoutSubtreeIfNeeded()
        #expect(sidebar.listSwap.region.isDrawn)
    }

    @Test func clearingTheHelperGivesTheRegionBackAndTakesItsViewOut() throws {
        let helper = FakeHelper()
        let (sidebar, provider) = sidebar(helper)
        helper.isDrawn = true
        draw(sidebar)
        let view = try #require(helper.view)
        #expect(sidebar.edgeFade.isHidden)
        // The setting was cleared: the host has no view; then the provider has no helper at all.
        helper.view = nil
        draw(sidebar)
        #expect(view.superview == nil)
        #expect(!sidebar.edgeFade.isHidden)
        #expect(!sidebar.aboveFade.isHidden)
        #expect(!sidebar.listSwap.region.isDrawn)
        provider.helper = nil
        draw(sidebar)
        #expect(sidebar.listSwap.region.mounted == nil)
        #expect(!sidebar.edgeFade.isHidden)
    }

    @Test func editModeShowsCmuxsOwnSidebar() throws {
        let helper = FakeHelper()
        let (sidebar, _) = sidebar(helper)
        helper.isDrawn = true
        draw(sidebar)
        sidebar.setEditingItems(true)
        draw(sidebar)
        #expect(try #require(helper.view).isHidden)
        #expect(!sidebar.edgeFade.isHidden)
        sidebar.setEditingItems(false)
        draw(sidebar)
        #expect(sidebar.edgeFade.isHidden)
    }

    @Test func aDrawnHelperTakesTheListFromAnExtensionAndGivesItBack() {
        let helper = FakeHelper()
        let (sidebar, _) = sidebar(helper)
        let list = FakeList()
        sidebar.listReplacement = FakeListReplacement(list)
        draw(sidebar)
        #expect(list.view.superview === sidebar)
        helper.isDrawn = true
        draw(sidebar)
        #expect(list.view.superview == nil)
        #expect(sidebar.edgeFade.isHidden)
        helper.isDrawn = false
        draw(sidebar)
        #expect(list.view.superview === sidebar)
    }

    @Test func focusSidebarGivesTheKeyboardToTheSideThatShows() throws {
        let helper = FakeHelper()
        let (sidebar, _) = sidebar(helper)
        let view = try #require(helper.view)
        #expect(sidebar.listSwap.region.keyView(else: sidebar.list) === sidebar.list)
        helper.isDrawn = true
        draw(sidebar)
        #expect(sidebar.listSwap.region.keyView(else: sidebar.list) === view)
        helper.isDrawn = false
        draw(sidebar)
        #expect(sidebar.listSwap.region.keyView(else: sidebar.list) === sidebar.list)
    }
}
