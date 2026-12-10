import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The Create a Space page covers the sidebar from the titlebar row down to the footer. It has no fill, so every
/// view laid out under it is cleared (alpha 0, never hidden, so the switch slide and the rows' layout run as usual
/// under it), and given back when the page goes. A hidden list left the Chief row at a stale height under the new
/// space's workspace (2026-12-07).
@MainActor @Suite struct SpaceComposerCoverTests {
    private func sidebar() -> SidebarView {
        let sidebar = SidebarView(model: SidebarModel(sections: []), design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.layoutSubtreeIfNeeded()
        return sidebar
    }

    private func draw(_ sidebar: SidebarView) {
        sidebar.needsLayout = true
        sidebar.layoutSubtreeIfNeeded()
    }

    @Test func thePageClearsTheListUnderItWithoutHidingIt() {
        let sidebar = sidebar()
        let page = SpaceComposerView()
        sidebar.spaceComposer = page
        draw(sidebar)
        #expect(page.superview === sidebar)
        #expect(page.frame.minY == sidebar.titlebarHeight)
        #expect(sidebar.edgeFade.alphaValue == 0)
        #expect(!sidebar.edgeFade.isHidden)
        #expect(sidebar.aboveFade.alphaValue == 0)
        #expect(page.alphaValue == 1)
    }

    @Test func aLayoutWhileThePageShowsKeepsTheListCleared() {
        let sidebar = sidebar()
        sidebar.spaceComposer = SpaceComposerView()
        draw(sidebar)
        sidebar.setChromeRevealed(true)
        draw(sidebar)
        #expect(sidebar.edgeFade.alphaValue == 0)
        #expect(sidebar.aboveFade.alphaValue == 0)
    }

    @Test func thePageGoingGivesTheListBack() {
        let sidebar = sidebar()
        let page = SpaceComposerView()
        sidebar.spaceComposer = page
        draw(sidebar)
        sidebar.spaceComposer = nil
        draw(sidebar)
        #expect(page.superview == nil)
        #expect(sidebar.edgeFade.alphaValue == 1)
        #expect(sidebar.composerHidden.isEmpty)
    }

    @Test func aClosingPageLeavesTheComposerSlotAtOnce() {
        let sidebar = sidebar()
        sidebar.spaceComposer = SpaceComposerView()
        draw(sidebar)
        sidebar.closeSpaceComposer(.created)
        #expect(sidebar.spaceComposer == nil)
        #expect(sidebar.edgeFade.alphaValue == 1)
    }
}
