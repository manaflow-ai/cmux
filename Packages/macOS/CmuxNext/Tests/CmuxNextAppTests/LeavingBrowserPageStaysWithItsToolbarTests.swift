import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextBrowser
@testable import CmuxNextDaemon
@testable import CmuxNextPages
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// A switch from a browser tab to a tab that has not painted (a chat, a Markdown file, Settings, a New Tab page with no
/// spare) keeps the browser's view on screen until the next tab's first frame (the pane's paint hold). The page under
/// it was told hidden in the key's own turn, so the pane showed the browser's toolbar, with the old address, over an
/// emptied page area for the length of the hold (film of 2026-12-07, Cmd-T from a browser tab: the page area emptied 8
/// refreshes after the key, the address row left 25 refreshes after that). The page now leaves with the toolbar that
/// shows it: its hide is owed while the hold keeps the browser's view, and applied when that view goes, at the hold's
/// limit at the latest. Every other switch hides the page in its own turn, as before. Runs a real `PaneController`
/// in a window, with a browser page that records what the content lifecycle tells it.
@Suite(.closesItsWindows, .inTreePagesOff)
@MainActor struct LeavingBrowserPageStaysWithItsToolbarTests {
    final class Provider: InternalPageProvider {
        let page = InternalPageID(rawValue: "leaving-browser-test")
        var title: String { "Notes" }
        var symbol: String { "doc" }
        /// The page the next tab shows; nil: a plain view, with nothing to wait for.
        var web: PageWebView?
        func makeView(for key: String, in window: WindowController?) -> NSView { web ?? NSView() }
    }

    private final class Rig {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let provider = Provider()
        let state: WindowState
        let pane: PaneController
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 500), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        var pages: [PageWebView] = []

        init() throws {
            _ = NSApplication.shared
            let store = services.daemon.store
            let identity = #"{"app":"cmux-tui","protocol":1,"session":"leaving-browser-test","generation":"g1"}"#
            store.connectionState = .connected(try JSONDecoder().decode(DaemonIdentity.self, from: Data(identity.utf8)))
            let snapshot = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [snapshot])
            store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])]))
            let model = try #require(store.workspaces.first?.screens.first?.panes.first)
            state = WindowState(record: try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8)))
            services.pages.register(provider)
            pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
            window.isReleasedWhenClosed = false
            pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
            window.contentView = pane.view
            window.orderFrontRegardless()
            // The layout reports the pane on screen, as it does in the app: a pane left hidden tells no page of its
            // tabs shown at all, so nothing here would have a page on screen to keep or to hide.
            pane.setPresence(.visible)
        }

        /// A browser tab in the pane whose page records the lifecycle's shows and hides.
        func browserTab(_ host: String) -> (key: String, page: MockBrowserTab) {
            let local = LocalBrowserTab.make(url: URL(string: "https://\(host).example/"))
            let page = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: local.url))
            services.cache.install(page, for: local.id)
            state.localBrowserTabs[pane.paneKey].append(local)
            pane.syncStripFromStore()
            return (local.id, page)
        }

        /// A page tab in the pane. `painted` false: its page has not drawn, so the pane keeps what it shows until it does.
        func pageTab(painted: Bool) throws -> (key: String, web: PageWebView?) {
            let web: PageWebView? = try painted ? nil : #require(PageWebView(descriptor: .files, routes: []))
            if let web { pages.append(web) }
            provider.web = web
            let key = services.pages.open(provider.page, in: pane.paneKey, of: services.daemon.store)
            _ = try #require(services.pages.view(for: key)) // made now, with this page
            provider.web = nil
            pane.syncStripFromStore()
            return (key, web)
        }

        func select(_ key: String) {
            pane.applySelection(StripTabID(key))
            pane.showSelected()
        }

        var chrome: NSView? { pane.view.browserChrome.chrome }
        var owed: OwedPageHides { services.cache.owedHides }

        func close() {
            pane.teardown()
            pages.forEach { $0.close() }
            window.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBrowserPageLeftForAPageThatHasNotPaintedStaysUntilThatPagePaints() throws {
        let rig = try Rig()
        defer { rig.close() }
        let browser = rig.browserTab("leaving")
        let notes = try rig.pageTab(painted: false)
        rig.select(browser.key)
        try #require(rig.pane.currentTabKey == browser.key && !browser.page.isContentHidden)
        let chrome = try #require(rig.chrome)
        let told = browser.page.commands.count

        rig.select(notes.key)

        try #require(rig.pane.view.paintHold.kept === chrome, "the pane did not keep the browser for a page that has not painted")
        #expect(!browser.page.isContentHidden, "the browser's toolbar stayed on screen over a page already told hidden")
        #expect(rig.owed.owes(browser.key))
        #expect(rig.services.cache.phase(of: browser.key) == .mountedHidden, "the tab is not the pane's shown tab any more")

        try #require(notes.web).notePainted()

        #expect(rig.pane.view.paintHold.kept == nil)
        #expect(browser.page.isContentHidden, "the page stayed shown after the toolbar that showed it left")
        #expect(!rig.owed.owes(browser.key))
        #expect(browser.page.commands.dropFirst(told).filter { $0 == .occlude(true) }.count == 1, "the page was told hidden more than once")
    }

    @Test(.timeLimit(.minutes(1)))
    func aBrowserPageLeftForContentThatIsReadyHidesInTheSameTurn() throws {
        let rig = try Rig()
        defer { rig.close() }
        let browser = rig.browserTab("leaving")
        let notes = try rig.pageTab(painted: true)
        rig.select(browser.key)
        try #require(!browser.page.isContentHidden)

        rig.select(notes.key)

        #expect(rig.pane.view.paintHold.kept == nil)
        #expect(browser.page.isContentHidden, "nothing keeps the browser's view: its page hides in the turn of the switch")
        #expect(!rig.owed.owes(browser.key))
    }

    @Test(.timeLimit(.minutes(1)))
    func aSwitchToAnotherBrowserTabHidesTheFirstInTheSameTurn() throws {
        let rig = try Rig()
        defer { rig.close() }
        let first = rig.browserTab("first"), second = rig.browserTab("second")
        rig.select(first.key)
        try #require(!first.page.isContentHidden)

        rig.select(second.key)

        #expect(first.page.isContentHidden, "the pane's one browser view shows the second page: the first hides at once")
        #expect(!rig.owed.owes(first.key))
        #expect(!second.page.isContentHidden)
    }

    /// Back to the browser tab before the other page painted: its page never left the screen, so it is never told
    /// hidden (before, it was hidden and shown again: one hide and one show of the page's window for nothing).
    @Test(.timeLimit(.minutes(1)))
    func aBrowserTabShownAgainBeforeTheNextPagePaintsIsNeverHidden() throws {
        let rig = try Rig()
        defer { rig.close() }
        let browser = rig.browserTab("leaving")
        let notes = try rig.pageTab(painted: false)
        rig.select(browser.key)
        let told = browser.page.commands.count
        rig.select(notes.key)
        try #require(rig.owed.owes(browser.key))

        rig.select(browser.key)

        #expect(rig.pane.currentTabKey == browser.key)
        #expect(!rig.owed.owes(browser.key))
        #expect(!browser.page.isContentHidden)
        #expect(!browser.page.commands.dropFirst(told).contains(.occlude(true)), "the page was told hidden on the way: \(browser.page.commands)")
        // The other page's late first frame hides nothing.
        try #require(notes.web).notePainted()
        #expect(!browser.page.isContentHidden)
    }

    /// The bound: a hold that ends without running its work (a teardown cancels it) still leaves no page shown past
    /// the hold's limit. The limit runs on the test's clock, so nothing here waits for time to pass.
    @Test(.timeLimit(.minutes(1)))
    func noBrowserPageStaysShownPastTheHoldsLimit() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let clock = ManualClock()
        rig.owed.clock = clock
        let browser = rig.browserTab("leaving")
        let notes = try rig.pageTab(painted: false)
        rig.select(browser.key)
        rig.select(notes.key)
        try #require(rig.owed.owes(browser.key) && !browser.page.isContentHidden)

        rig.pane.view.paintHold.cancel()
        try await clock.waitForSleeper()
        clock.advance(by: PanePaintHold.limit - .milliseconds(1))
        for _ in 0..<50 { await Task.yield() }
        #expect(!browser.page.isContentHidden)
        clock.advance(by: .milliseconds(1))
        for _ in 0..<50 { await Task.yield() }

        #expect(browser.page.isContentHidden, "a browser page stayed shown past the hold's limit")
        #expect(!rig.owed.owes(browser.key))
    }

    /// A run of switches to pages that have not painted hands the pane's hold on, and the kept toolbar with it, for
    /// longer than the bound. The bound hid the page under a toolbar that stayed until the run ended (film of
    /// 2026-12-08: seven switches 90 ms apart, the address row over an emptied page for 28 refreshes, where a build
    /// from before the hide was owed had 4). The page stays while the hold keeps its toolbar, and leaves in the step
    /// the toolbar does. The hold's limit and the hide's bound run on the test's clocks.
    @Test(.timeLimit(.minutes(1)))
    func aRunOfSwitchesLongerThanTheBoundKeepsThePageUntilItsToolbarLeaves() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let bound = ManualClock(), limit = ManualClock()
        rig.owed.clock = bound
        rig.pane.view.paintHold.clock = limit
        let browser = rig.browserTab("leaving")
        var run: [(key: String, web: PageWebView?)] = []
        for _ in 0..<7 { try run.append(rig.pageTab(painted: false)) }
        rig.select(browser.key)
        try #require(rig.pane.currentTabKey == browser.key && !browser.page.isContentHidden)
        let chrome = try #require(rig.chrome)
        let told = browser.page.commands.count
        let mark = InputJournal.shared.entries(last: 1).last?.seq ?? 0

        for (step, page) in run.enumerated() { // 90 ms apart: the seventh ends 630 ms after the first, past the 500 ms bound
            rig.select(page.key)
            try #require(rig.pane.view.paintHold.kept === chrome, "switch \(step + 1) did not hand the kept browser on")
            try await limit.waitForSleeper() // this switch's hold counts its own limit
            try await bound.waitForSleeper() // the hide's bound is counted: again, once it passed under a kept toolbar
            limit.advance(by: .milliseconds(90))
            bound.advance(by: .milliseconds(90))
            for _ in 0..<50 { await Task.yield() }
            #expect(!browser.page.isContentHidden, "\((step + 1) * 90) ms into the run the page was hidden under a toolbar the hold still keeps")
            #expect(rig.owed.owes(browser.key))
            #expect(rig.pane.view.paintHold.kept === chrome)
        }

        try #require(run.last?.web).notePainted()

        #expect(rig.pane.view.paintHold.kept == nil)
        #expect(browser.page.isContentHidden, "the page stayed shown after the toolbar that showed it left")
        #expect(!rig.owed.owes(browser.key))
        bound.advance(by: .seconds(2)) // the bound counted last finds nothing owed
        for _ in 0..<50 { await Task.yield() }
        let hides = browser.page.commands.dropFirst(told).filter { $0 == .occlude(true) }.count
        #expect(hides == 1, "the page was told hidden \(hides) times")
        let rows = InputJournal.shared.entries().filter { $0.seq > mark }.compactMap { entry -> String? in
            if case .content(let tab, let event) = entry.kind, tab == browser.key { return event }
            return nil
        }
        #expect(!rows.contains { $0.hasPrefix("page-hide applied by=limit") }, "the bound hid the page during the run: \(rows)")
    }

    /// A closing browser tab whose replacement has not painted yet stays on screen through `paintHold` / `OwedPageHides`
    /// until the replacement paints (no blank pane on Cmd+W), while closing onto an already-painted replacement hides the
    /// closing browser tab in the same turn.
    @Test(.timeLimit(.minutes(1)))
    func aClosingBrowserTabStaysUntilAnUnpaintedReplacementPaintsAndHidesWhenReady() throws {
        let rig = try Rig()
        defer { rig.close() }
        let browser = rig.browserTab("closing")
        let notes = try rig.pageTab(painted: false)
        rig.select(browser.key)
        try #require(!browser.page.isContentHidden)
        let chrome = try #require(rig.chrome)

        rig.state.localBrowserTabs[rig.pane.paneKey].removeAll { $0.id == browser.key }
        rig.pane.syncStripFromStore()
        rig.select(notes.key)

        #expect(rig.pane.view.paintHold.kept === chrome, "a closing browser tab left before its unpainted replacement drew")
        #expect(rig.owed.owes(browser.key), "the closing browser tab's hide was not owed through paintHold")
        #expect(!browser.page.isContentHidden, "the closing browser tab's page hid under its held toolbar")

        try #require(notes.web).notePainted()
        #expect(rig.pane.view.paintHold.kept == nil)
        #expect(!rig.owed.owes(browser.key))
        #expect(browser.page.isContentHidden, "the closing browser tab's page stayed shown after the replacement painted")

        let readyBrowser = rig.browserTab("closing-ready")
        let readyNotes = try rig.pageTab(painted: true)
        rig.select(readyBrowser.key)
        try #require(!readyBrowser.page.isContentHidden)

        rig.state.localBrowserTabs[rig.pane.paneKey].removeAll { $0.id == readyBrowser.key }
        rig.pane.syncStripFromStore()
        rig.select(readyNotes.key)

        #expect(rig.pane.view.paintHold.kept == nil)
        #expect(!rig.owed.owes(readyBrowser.key), "a closing browser tab owed a hide even though its replacement was already painted")
        #expect(readyBrowser.page.isContentHidden, "a closing browser tab onto a ready replacement did not hide in the same turn")
    }
}
