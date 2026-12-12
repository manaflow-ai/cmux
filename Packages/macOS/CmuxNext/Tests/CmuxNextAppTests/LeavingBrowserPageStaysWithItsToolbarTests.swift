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
///
/// A close is the same wait: Cmd-W on a web tab onto a tab that has not painted kept nothing of the closed tab, so
/// the pane's page area was empty until the next tab drew (film of 2026-12-07). The pane now keeps a closed tab it
/// still shows (`PaneController.keepsClosed`): its page stays with its toolbar until the next tab's first frame, and
/// what takes its content away (here: asking the page to close) runs after that, once.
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

    /// How often a closure ran.
    private final class Count { var value = 0 }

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

        /// A page tab the pane never showed: its view is made, with a page that has not drawn, when the pane shows it
        /// (a Markdown file or a chat not selected since launch).
        func coldPageTab() throws -> (key: String, web: PageWebView) {
            let web = try #require(PageWebView(descriptor: .files, routes: []))
            pages.append(web)
            provider.web = web // taken when the view is made
            let key = services.pages.open(provider.page, in: pane.paneKey, of: services.daemon.store)
            pane.syncStripFromStore()
            return (key, web)
        }

        /// The local half of a close of browser tab `key`, as in the key's turn: the tab leaves the strip, and `next` is
        /// the tab selected in its place. The pane's show of it is still to come (`showSelected`).
        func closeLocally(_ key: String, selecting next: String) {
            state.localBrowserTabs[pane.paneKey].removeAll { $0.id == key }
            pane.syncStripFromStore()
            pane.applySelection(StripTabID(next))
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

    /// A tab that left the strip (it is closing) and that its pane does not keep (`keepsClosed`: its page was asked to
    /// close already, and is going) is never the page a hold keeps: its page hides in the turn the pane shows the next
    /// tab, as before, and its toolbar leaves with it (a hold keeps a browser's view only with its page).
    @Test(.timeLimit(.minutes(1)))
    func aBrowserTabThatLeftTheStripIsHiddenInTheSameTurn() throws {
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

        #expect(!rig.owed.owes(browser.key), "a closing tab's page was kept on screen")
        #expect(rig.pane.view.paintHold.kept !== chrome, "the closing tab's toolbar was kept over its emptied page")
        #expect(browser.page.isContentHidden || rig.services.cache.existingBrowser(browser.key) == nil, "the page neither hid nor closed")
    }

    /// Cmd-W on a web tab onto a tab that has not painted: the pane keeps the closed tab, page and toolbar, until the
    /// next tab's first frame, and the work that takes its content away (asking its page to close) runs 0 times while
    /// it shows and once after. Before, the page hid and the toolbar left in the turn the pane showed the next tab, and
    /// the pane's page area was empty until that tab drew.
    @Test(.timeLimit(.minutes(1)))
    func aClosedBrowserTabItsPaneKeepsStaysWithItsPageUntilTheNextTabPaints() async throws {
        let rig = try Rig()
        defer { rig.close() }
        // Both limits on clocks that never move: the hold's short limit is a few frames of real time, which a loaded
        // run passed before the next tab painted here, so the hold ended by its limit and the work ran early.
        rig.pane.closedKeeps.clock = ManualClock()
        rig.pane.view.paintHold.clock = ManualClock()
        let browser = rig.browserTab("closing")
        let notes = try rig.coldPageTab()
        rig.select(browser.key)
        try #require(rig.pane.currentTabKey == browser.key && !browser.page.isContentHidden)
        let chrome = try #require(rig.chrome)
        let told = browser.page.commands.count
        let asked = Count()

        rig.closeLocally(browser.key, selecting: notes.key)
        try #require(rig.pane.currentTabKey == browser.key, "setup: the pane swapped before its next frame")
        let keeps = rig.pane.keepsClosed(browser.key, web: true, then: { asked.value += 1 })
        try #require(keeps, "the pane keeps nothing of a closed tab it still shows")
        rig.pane.showSelected() // the pane's next frame

        try #require(rig.pane.currentTabKey == notes.key)
        #expect(rig.pane.view.paintHold.kept === chrome, "the pane kept nothing of the closed tab for a page that has not painted")
        #expect(!browser.page.isContentHidden, "the closed tab's page was hidden while its view still showed")
        #expect(rig.owed.owes(browser.key))
        for _ in 0..<50 { await Task.yield() }
        #expect(asked.value == 0, "the closed tab's content was taken away while the pane still showed it")

        notes.web.notePainted()

        #expect(rig.pane.view.paintHold.kept == nil)
        #expect(browser.page.isContentHidden, "the page stayed shown after the view that showed it left")
        let hides = browser.page.commands.dropFirst(told).filter { $0 == .occlude(true) }.count
        #expect(hides == 1, "the page was told hidden \(hides) times")
        #expect(asked.value == 0, "the work ran inside the step that ended the hold")
        for _ in 0..<2_000 where asked.value == 0 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(asked.value == 1, "the work ran \(asked.value) times after the next tab painted")
        #expect(!rig.pane.closedKeeps.keeps(browser.key))
    }

    /// A close onto a tab that is ready: the pane shows it in the key's turn, nothing shows the closed tab any more, and
    /// nothing is kept or made to wait (as before).
    @Test(.timeLimit(.minutes(1)))
    func aClosedTabItsPaneNoLongerShowsIsNotKept() throws {
        let rig = try Rig()
        defer { rig.close() }
        let browser = rig.browserTab("closing")
        let notes = try rig.pageTab(painted: true)
        rig.select(browser.key)
        try #require(rig.pane.currentTabKey == browser.key)

        rig.closeLocally(browser.key, selecting: notes.key)
        rig.pane.showSelected()

        try #require(rig.pane.currentTabKey == notes.key)
        let asked = Count()
        let keeps = rig.pane.keepsClosed(browser.key, web: true, then: { asked.value += 1 })
        #expect(!keeps, "a close waits for a pane that no longer shows the closed tab")
        #expect(asked.value == 0, "work of a tab that was not kept ran from the pane: the caller runs it")
        #expect(!rig.pane.closedKeeps.keeps(browser.key))
    }

    /// A pane nobody sees keeps nothing: a close of its shown tab goes on at once, as before.
    @Test(.timeLimit(.minutes(1)))
    func aPaneThatIsNotOnScreenKeepsNothing() throws {
        let rig = try Rig()
        defer { rig.close() }
        let browser = rig.browserTab("closing")
        let notes = try rig.coldPageTab()
        rig.select(browser.key)
        try #require(rig.pane.currentTabKey == browser.key)

        rig.window.orderOut(nil)
        rig.closeLocally(browser.key, selecting: notes.key)

        let keeps = rig.pane.keepsClosed(browser.key, web: true)
        #expect(!keeps, "a close waits for a pane that is not on screen")
    }

    /// A web tab whose close asks its page nothing (a page with nothing to decide, an engine that never asks: the app
    /// closes the tab itself) is kept as every other tab is. The count: what takes its content away (the daemon half
    /// of the close) runs 0 times while the pane still shows the tab and once after the next tab's first frame.
    /// Before, that close kept only a tab with no page: the page went in the close's own turn, the pane's next frame
    /// had nothing to keep (`show pane ... from=-`, no hold) and the page area was empty until the next tab drew
    /// (a take of 2026-12-08: 7 refreshes).
    @Test(.timeLimit(.minutes(1)))
    func aWebTabClosedWithoutAskingItsPageStaysUntilTheNextTabPaints() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.pane.closedKeeps.clock = ManualClock()
        rig.pane.view.paintHold.clock = ManualClock()
        let browser = rig.browserTab("closing")
        let notes = try rig.coldPageTab()
        rig.select(browser.key)
        try #require(rig.pane.currentTabKey == browser.key && !browser.page.isContentHidden)
        let chrome = try #require(rig.chrome)
        let sent = Count()

        rig.closeLocally(browser.key, selecting: notes.key)
        try #require(rig.pane.currentTabKey == browser.key, "setup: the pane swapped before its next frame")
        // As the close's daemon half asks (`PaneController.send`): not told that the tab is a web tab.
        let keeps = rig.pane.keepsClosed(browser.key, then: { sent.value += 1 })
        #expect(keeps, "the pane keeps nothing of a closed web tab whose page was not asked")
        rig.pane.showSelected() // the pane's next frame

        try #require(rig.pane.currentTabKey == notes.key)
        #expect(rig.pane.view.paintHold.kept === chrome, "the pane kept nothing of the closed tab for a page that has not painted")
        #expect(!browser.page.isContentHidden, "the closed tab's page was hidden while its view still showed")
        for _ in 0..<50 { await Task.yield() }
        #expect(sent.value == 0, "the closed tab's content was taken away while the pane still showed it")

        notes.web.notePainted()

        #expect(rig.pane.view.paintHold.kept == nil)
        for _ in 0..<2_000 where sent.value == 0 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(sent.value == 1, "the daemon half ran \(sent.value) times after the next tab painted")
        #expect(!rig.pane.closedKeeps.keeps(browser.key))
    }

    /// A web tab whose page is gone already (it closed itself, or answered a person's close by closing) has nothing
    /// to keep: its close goes on at once, as before.
    @Test(.timeLimit(.minutes(1)))
    func aWebTabWhosePageIsGoneIsNotKept() throws {
        let rig = try Rig()
        defer { rig.close() }
        let browser = rig.browserTab("closing")
        let notes = try rig.coldPageTab()
        rig.select(browser.key)
        try #require(rig.pane.currentTabKey == browser.key)

        browser.page.close()
        rig.closeLocally(browser.key, selecting: notes.key)

        let sent = Count()
        let keeps = rig.pane.keepsClosed(browser.key, then: { sent.value += 1 })
        #expect(!keeps, "a close waits for a page that is gone")
        #expect(sent.value == 0, "work of a tab that was not kept ran from the pane: the caller runs it")
        #expect(!rig.pane.closedKeeps.keeps(browser.key))
    }
}
