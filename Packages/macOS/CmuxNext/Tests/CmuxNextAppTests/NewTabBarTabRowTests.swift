import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextTabs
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

    /// A New Tab page with its bar needs no room in the tab row either (Lawrence 2026-12-07: the tabs and the + moved
    /// 3 pt on every switch to or from a New Tab page). It reported the chats' kept tools width, and its pane kept that
    /// room at the row's end while any other tab showed (``PaneTrailingSlots``), so the strip ended at another place.
    @Test func aNewTabPageWithItsBarNeedsNoTabRowRoom() throws {
        let view = try Self.page(newTab: true)
        view.topBar.set(NSView()) { 34 }
        #expect(view.tabRowToolsNeed == nil, "the New Tab page kept room in the tab row for tools it never shows")
        // As its pane records it: a tab with no pane buttons and no tools takes no room, so the strip ends at one place
        // whichever tab is selected.
        var slots = PaneTrailingSlots()
        let tabs = [TabItem(id: TabID("ntp"), title: "New Tab"), TabItem(id: TabID("web"), title: "Web")]
        slots.record(.init(intrinsic: 0, shared: 3, tools: view.tabRowToolsNeed), for: tabs[0].id, live: tabs)
        slots.record(.init(intrinsic: 0), for: tabs[1].id, live: tabs)
        #expect(slots.reserve(in: 1200, besides: tabs[1].id) == slots.reserve(in: 1200, besides: tabs[0].id))
    }

    @Test func aChatStillSharesTheTabRow() throws {
        let view = try Self.page(newTab: false)
        view.topBar.set(NSView()) { 34 } // the bar shows only on a New Tab page
        #expect(view.tabRowToolsWidth ?? 0 > 0, "a chat's header tools left the tab row")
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
