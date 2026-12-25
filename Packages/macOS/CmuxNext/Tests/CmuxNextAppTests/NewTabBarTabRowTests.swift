import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextBrowser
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

    /// Lucas 2026-12-07: a dark strip under a New Tab page's omnibar, in no color of the theme. The pane offers its row
    /// to every view whose tools' need fits (``PaneTabRowSharing/fitsTabRow(room:)``), which the bar does not gate; the
    /// offered page mounted its tab-row header and cleared its background in the row's band. With the bar, no row.
    @Test func aNewTabPageWithItsBarIsOfferedNoRow() throws {
        let view = try Self.page(newTab: true)
        view.topBar.set(NSView()) { 34 }
        view.setTabRow(height: 36, trailingInset: 0)
        #expect((view.model.tabRow.offered?.height ?? 0) == 0, "the New Tab page took the tab row under its omnibar row")
        #expect(view.tabRowCoverHeight == 0)
    }

    @Test func aChatIsStillOfferedTheRow() throws {
        let view = try Self.page(newTab: false)
        view.topBar.set(NSView()) { 34 }
        view.setTabRow(height: 36, trailingInset: 0)
        #expect((view.model.tabRow.offered?.height ?? 0) > 0, "a chat lost its tab row")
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

    @Test func aNewTabPageInstallsTheSharedOmnibarFaviconSource() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let view = try Self.page(newTab: true)
        defer { view.close() }
        view.attachOmnibarRow(key: "tab-new", machine: nil, services: services)
        let row = try #require(view.topBar.view as? NewTabOmnibarRow)
        #expect(row.chrome.addressBar.rowFavicon != nil,
                "New Tab rows must receive the same favicon source as browser-tab rows")
    }
}
