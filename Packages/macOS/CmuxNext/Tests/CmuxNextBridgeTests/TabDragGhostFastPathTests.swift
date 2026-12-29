import AppKit
import CmuxNextBridge
import CmuxNextTabs
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.closesItsWindows)
struct TabDragGhostFastPathTests {
    @Test func pureScreenTranslationReusesLocalRenderStateAndOnlyMovesWindow() throws {
        let ghost = TabDragGhostPanel(tabImage: nil, tabSize: CGSize(width: 160, height: 28),
                                      grabOffset: CGPoint(x: 20, y: 14), aspect: 1.6, scale: 2, onGlass: false)
        defer { ghost.panel.closeAfterTest() }

        ghost.render(TabDragGhostMotion(rect: CGRect(x: 100, y: 100, width: 160, height: 28), cardness: 0))
        let state1 = try #require(ghost.lastRenderLocalState)
        let origin1 = ghost.panel.frame.origin

        // Pure integer screen-space translation preserves panel-local state identically while moving the window.
        ghost.render(TabDragGhostMotion(rect: CGRect(x: 140, y: 120, width: 160, height: 28), cardness: 0))
        #expect(ghost.lastRenderLocalState == state1)
        #expect(ghost.panel.frame.origin != origin1)

        // Changing cardness updates local render state cleanly.
        ghost.render(TabDragGhostMotion(rect: CGRect(x: 140, y: 120, width: 160, height: 28), cardness: 0.5))
        #expect(ghost.lastRenderLocalState != state1)
        #expect(ghost.lastRenderLocalState?.thumbOpacity == 0.5)
    }
}
