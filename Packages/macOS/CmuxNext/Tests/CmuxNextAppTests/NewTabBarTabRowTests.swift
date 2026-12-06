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

    /// https://github.com/manaflow-ai/cmux/issues/73119: the omnibar stood a strip's height below the tabs. The bar sits
    /// at the page view's top edge (right under the pane's tab strip), full width, at the row's height now; the page
    /// starts right under it, with no band between. A smaller row (Compact) moves the page up at the next layout.
    @Test func theBarSitsAtTheTopAndThePageRightUnderIt() throws {
        let view = try Self.page(newTab: true)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        var rowHeight: CGFloat = 40
        let bar = NSView()
        view.topBar.set(bar) { rowHeight }
        view.layoutSubtreeIfNeeded()
        func check(_ height: CGFloat, _ label: String) {
            let top = view.isFlipped ? bar.frame.minY : view.bounds.maxY - bar.frame.maxY
            #expect(top == 0 && bar.frame.minX == 0 && bar.frame.width == view.bounds.width, "\(label): the bar left the top edge: \(bar.frame)")
            #expect(bar.frame.height == height, "\(label): the bar is \(bar.frame.height) pt, not the row's \(height)")
            let page = view.topBar.contentFrame(in: view.bounds)
            let gap = view.isFlipped ? page.minY - bar.frame.maxY : bar.frame.minY - page.maxY
            #expect(gap == 0 && page.height == view.bounds.height - height, "\(label): a band between the bar and the page: \(page)")
        }
        check(40, "Default")
        rowHeight = 34
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        check(34, "Compact")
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
