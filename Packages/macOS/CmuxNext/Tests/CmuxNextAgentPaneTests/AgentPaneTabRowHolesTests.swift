#if DEBUG
import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Lawrence 2026-10-21 (msg 8412, "default behavior, show the tabs in agent chats"): with the chat's
/// tools in the tab row the pane lays the chat over its tab
/// row, and since the chat shows in Chromium by default (`agent.chromium`) the chat is a child window
/// above the whole pane: it covered the pane's native tabs and toolbar, so an agent chat showed no
/// tabs. While the chat shares the row, its Chromium page leaves the tabs and the toolbar uncovered
/// (holes in the page window), and only its own tools draw in the row.
@Suite(.serialized)
@MainActor
struct AgentPaneTabRowHolesTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// The holes the page window has, back in the chat view's coordinates measured from its top-left
    /// corner. The chat view is not flipped, so y 0 of its own coordinates is its bottom: holes there
    /// cut the composer's footer row out of the page and leave the tabs covered (Lucas 2026-10-23).
    private func holes(_ page: FakeChromiumPage, in view: AgentPaneView) -> [CGRect] {
        page.occlusionRects.map { rect -> CGRect in
            let local = view.convert(rect, from: page.contentView)
            let top = view.isFlipped ? local.minY - view.bounds.minY : view.bounds.maxY - local.maxY
            return CGRect(x: local.minX, y: top, width: local.width, height: local.height).integral
        }
        .sorted { $0.minX < $1.minX }
    }

    /// Leo (2026-11-03, the nightly): "latest nightly still not fixed yet?" / "i mean the rectangle near the
    /// buttons". Alone in its pane a Chromium chat paints its own surface (`appearance.surfaces.agentPane`)
    /// across the whole row, but its page window leaves the pane's toolbar a hole, where the pane's own shade
    /// showed: a block of another color beside the tools (#33261). The toolbar hole paints the page's surface,
    /// so nothing in the row differs from the surface around it; a row the page leaves clear paints nothing.
    @Test func aLoneChromiumChatsToolbarHolePaintsThePagesSurface() {
        let chat = ThemeRGB(hex: 0x282938)
        #expect(AgentPaneTabRow.holeFill(chromium: true, shares: true, tabsShown: false, page: chat) == chat.cgColor)
        // Tabs shown: the page leaves the row clear, so the hole shows the same pane the page does.
        #expect(AgentPaneTabRow.holeFill(chromium: true, shares: true, tabsShown: true, page: chat) == nil)
        // WebKit: the page is under the toolbar and already paints there.
        #expect(AgentPaneTabRow.holeFill(chromium: false, shares: true, tabsShown: false, page: chat) == nil)
        // Out of the row, or a clear page (glass): nothing.
        #expect(AgentPaneTabRow.holeFill(chromium: true, shares: false, tabsShown: false, page: chat) == nil)
        #expect(AgentPaneTabRow.holeFill(chromium: true, shares: true, tabsShown: false, page: chat.withAlpha(0)) == nil)
    }

}
#endif
