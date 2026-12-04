import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import Testing

/// Lucas 2026-12-02: "the omnibar will go ontop of the tabs when navigating very fast or slow/loading". A page that
/// shares its pane's tab row is laid over the strip's row (``PaneTabRowSharing``), and a new or reloaded page shares it
/// with its last width until it reports. The New Tab page's omnibar row sits at the page view's top
/// (``AgentPaneTopBar``), so a New Tab page laid over the row put the bar on the tabs. While the bar shows, the page
/// shares no row; a chat (no bar) still does.
@MainActor @Suite struct NewTabBarTabRowTests {
    struct Host: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { .mock }
    }

    static func page(newTab: Bool) throws -> AgentPaneView {
        _ = NSApplication.shared
        let model = AgentPaneModel(host: Host(), newTab: newTab ? AgentPaneNewTab(kind: .agent) : nil)
        let view = try #require(AgentPaneView(model: model, source: .bundled(URL(filePath: "/dev/null"))), "setup: no page view")
        // The page's tools reported a width, as a chat's header does (and as a reloaded page keeps until it reports).
        model.tabRow.report(width: 120)
        return view
    }

    @Test func aNewTabPageWithItsBarSharesNoTabRow() throws {
        let view = try Self.page(newTab: true)
        try #require(view.tabRowToolsWidth ?? 0 > 0, "setup: the page shares the row before it has a bar")
        view.topBar.set(NSView()) { 34 }
        #expect(view.tabRowToolsWidth == nil, "the New Tab page laid over the tab row: its bar covered the tabs")
        #expect(!view.drawsInTabRow(room: 1000))
    }

    @Test func aChatStillSharesTheTabRow() throws {
        let view = try Self.page(newTab: false)
        view.topBar.set(NSView()) { 34 } // the bar shows only on a New Tab page
        #expect(view.tabRowToolsWidth ?? 0 > 0, "a chat's header tools left the tab row")
    }

    /// "it should be gone the moment that i enter a chat into the main composer": a Send leaves the page's New Tab screen
    /// for the chat view at once, while the chat's session starts (seconds). The bar went only when the session existed
    /// (`session.persist`), so it stayed over "Working for 3s". It goes with the page's `newTab.shows false`, and comes
    /// back when a failed start returns the page to its New Tab screen.
    @Test func theBarGoesTheMomentThePageLeavesForTheChat() async throws {
        let view = try Self.page(newTab: true)
        view.topBar.set(NSView()) { 34 }
        try #require(view.showsToolbarRow, "setup: the New Tab page shows its bar")
        _ = await view.model.respond(to: .newTabShows(false))
        #expect(!view.showsToolbarRow, "the omnibar row stayed over the chat the Send started")
        #expect(view.tabRowToolsWidth ?? 0 > 0, "the chat's header tools stayed out of the tab row")
        #expect(view.model.newTab != nil, "the page stopped being the tab's New Tab page before its chat exists")
        _ = await view.model.respond(to: .newTabShows(true))
        #expect(view.showsToolbarRow, "a start that failed returned the New Tab page without its bar")
    }

    /// The next New Tab context a page takes starts with its bar, whatever the page said before.
    @Test func aPageMadeANewTabPageAgainShowsItsBar() async throws {
        let view = try Self.page(newTab: false)
        view.topBar.set(NSView()) { 34 }
        _ = await view.model.respond(to: .newTabShows(false)) // a chat page: no New Tab page to leave
        view.becomeNewTab(AgentPaneNewTab(kind: .agent))
        #expect(view.showsToolbarRow, "a page made a New Tab page kept a stale left-the-page mark: no bar")
    }

    /// Cmd-L on a New Tab page focuses the omnibar row's field over it, as on a browser tab (the review of this change:
    /// the page's own field took it, the one the React omnibar had caught).
    @Test func focusLocationGoesToTheBarsField() throws {
        let view = try Self.page(newTab: true)
        var focused = 0
        view.topBar.set(NSView(), height: { 34 }, focus: { focused += 1 })
        view.focusLocation()
        #expect(focused == 1, "Cmd-L skipped the New Tab page's omnibar row")
    }
}
