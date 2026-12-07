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

    /// The pane offers its tab row to the view it shows; a New Tab page with its bar takes none (Lawrence 2026-12-07:
    /// "weird stuff at top of new tab page": a band of another color right under the omnibar row). The page lies under
    /// its bar, not under the strip, yet it took the row: it marked its document as one in the tab row, which clears the
    /// root's background and paints the page's color only below the row's height, so the row's height under the bar
    /// showed whatever lay behind the page (the window's color, after a theme change another color than the page's).
    @Test func aNewTabPageWithItsBarIsOfferedNoTabRow() throws {
        let view = try Self.page(newTab: true)
        view.topBar.set(NSView()) { 34 }
        view.offerTabRow(height: 34, trailingInset: 20, in: NSView())
        #expect((view.model.tabRow.offered?.height ?? 0) == 0, "the New Tab page took the tab row under its own bar")
        #expect(view.tabRowCoverHeight == 0, "the pane laid the New Tab page's ground as under the strip")
    }

    /// A chat (no bar) still takes the row it is offered.
    @Test func aChatTakesTheTabRowItIsOffered() throws {
        let chat = try Self.page(newTab: false)
        chat.offerTabRow(height: 34, trailingInset: 20, in: NSView())
        #expect((chat.model.tabRow.offered?.height ?? 0) > 0, "a chat's header tools left the tab row")
    }

    /// A New Tab page whose bar left (a prompt sent: the page left its New Tab view) takes the row at the next offer.
    @Test func aNewTabPageWhoseBarLeftTakesTheTabRow() throws {
        let view = try Self.page(newTab: true)
        view.topBar.set(NSView()) { 34 }
        view.offerTabRow(height: 34, trailingInset: 20, in: NSView())
        try #require((view.model.tabRow.offered?.height ?? 0) == 0, "setup: the page under its bar took the row")
        view.model.newTabViewLeft = true
        view.offerTabRow(height: 34, trailingInset: 20, in: NSView())
        #expect((view.model.tabRow.offered?.height ?? 0) > 0, "the page stayed out of the tab row after its bar left")
        #expect(view.tabRowToolsWidth ?? 0 > 0, "the chat's tools did not come back to the row")
    }

    /// A parked spare reserves its bar's height before the bar attaches (``AgentPaneTopBar/reserveHeight(_:)``): it lies
    /// under that room, not under the strip, so it takes no row either.
    @Test func aSpareWithAReservedBarIsOfferedNoTabRow() throws {
        let view = try Self.page(newTab: true)
        view.topBar.reserveHeight { 34 }
        view.offerTabRow(height: 34, trailingInset: 20, in: NSView())
        #expect((view.model.tabRow.offered?.height ?? 0) == 0, "the spare took the tab row under its reserved bar")
        #expect(view.tabRowToolsNeed == nil)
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
