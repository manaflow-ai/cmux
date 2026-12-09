import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons
@testable import CmuxNextPages
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Edge-case regressions covering live Chromium (`MockBrowserTab(.cef)`) `OwedPageHides` close/pending-browser
/// flows, lone-pane teardown before `whenApplied`, and `outgoingDidLeave` with real `PaneParkableContent` views.
@Suite(.serialized, .closesItsWindows, .inTreePagesOff)
@MainActor
struct ClosedTabPaintHoldEdgeCasesTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
            throw AgentPaneHostError.daemonStopped
        }
    }

    final class UnpaintedPageProvider: InternalPageProvider {
        let page = InternalPageID(rawValue: "cmdw-edge-unpainted-page")
        let title = "Unpainted"
        let symbol = "doc.text"
        var icon: IconName? { nil }
        var nextWeb: PageWebView?
        func makeView(for key: String, in window: WindowController?) -> NSView { nextWeb ?? NSView() }
    }

    final class UnpaintedIncoming: NSView, PaneFirstPaintGated {
        private var painted = false
        private var waiting: [() -> Void] = []
        var awaitsFirstPaint: Bool { !painted }
        func whenFirstPainted(_ body: @escaping () -> Void) { if painted { body() } else { waiting.append(body) } }
        func paint() {
            painted = true
            let callbacks = waiting; waiting = []
            callbacks.forEach { $0() }
        }
    }

    private static func drainMain() async {
        for _ in 0..<40 { await Task.yield() }
    }

    private static func turnRunLoop() {
        RunLoop.main.run(mode: .default, before: .distantPast)
    }

    private static func singleTabTree() -> DaemonTree {
        let p1 = DaemonPaneID(rawValue: 1)
        let pane = PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 101), title: "Only")])
        let screen = ScreenSnapshot(id: 1, active: true, activePane: p1, layout: .leaf(p1), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    // MARK: 1. Cmd+W on live Chromium browser tab -> unpainted replacement (paint + timeout paths)

    @Test func closingLiveChromiumBrowserOntoUnpaintedTabStaysVisibleUntilPaintAndTimeout() async throws {
        func makeFixture(
            host: String,
            configureClocks: (@MainActor (PaneController, AppServices) -> Void)? = nil
        ) async throws -> (
            shown: PaneCloseControllerTests.Shown,
            pane: PaneController,
            chrome: BrowserChromeView,
            browser: (key: String, page: MockBrowserTab),
            unpainted: (key: String, web: PageWebView)
        ) {
            let shown = try PaneCloseControllerTests.Shown(tree: Self.singleTabTree())
            var webToClose: PageWebView?
            var committed = false
            defer {
                if !committed {
                    webToClose?.close()
                    shown.end()
                }
            }
            let pane = try shown.controller(1)
            pane.setPresence(.visible)
            configureClocks?(pane, shown.services)
            let provider = UnpaintedPageProvider()
            shown.services.pages.register(provider)

            let web = try #require(PageWebView(descriptor: .files, routes: []))
            webToClose = web
            provider.nextWeb = web
            let unpaintedKey = shown.services.pages.open(provider.page, in: pane.paneKey, of: shown.services.daemon.store)
            _ = try #require(shown.services.pages.view(for: unpaintedKey))
            provider.nextWeb = nil

            let local = LocalBrowserTab.make(url: URL(string: "https://\(host).example/"))
            let page = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: local.url))
            shown.services.cache.install(page, for: local.id)
            shown.state.localBrowserTabs[pane.paneKey].append(local)
            pane.syncStripFromStore()

            pane.applySelection(StripTabID(local.id))
            pane.showSelected()
            await Self.drainMain()
            let chrome = try #require(pane.view.browserChrome.chrome)
            try #require(pane.currentTabKey == local.id && !page.isContentHidden)
            committed = true
            return (
                shown: shown,
                pane: pane,
                chrome: chrome,
                browser: (key: local.id, page: page),
                unpainted: (key: unpaintedKey, web: web)
            )
        }

        // Part A: Closing a live Chromium browser tab onto an unpainted tab stays visible through OwedPageHides until paint.
        do {
            let fixture = try await makeFixture(host: "closing-paint")
            defer {
                fixture.unpainted.web.close()
                fixture.shown.end()
            }

            _ = fixture.pane.prepareClose([StripTabID(fixture.browser.key)])
            try #require(fixture.pane.stripModel.selectedID?.rawValue == fixture.unpainted.key)
            fixture.pane.showSelected()

            #expect(fixture.pane.view.paintHold.kept === fixture.chrome, "live Chromium browser tab was not held in paintHold on Cmd+W")
            #expect(!fixture.browser.page.isContentHidden, "live Chromium browser tab hid before unpainted replacement painted")
            #expect(fixture.shown.services.cache.owedHides.owes(fixture.browser.key), "closing browser hide must be managed by OwedPageHides")
            #expect(fixture.shown.services.cache.browsers[fixture.browser.key] != nil, "closing browser released before paintHold ended")

            fixture.unpainted.web.notePainted()
            await Self.drainMain()
            #expect(fixture.pane.view.paintHold.kept == nil)
            #expect(fixture.browser.page.isContentHidden, "closing browser tab stayed visible after replacement painted")
            #expect(!fixture.shown.services.cache.owedHides.owes(fixture.browser.key))
            #expect(fixture.shown.services.cache.browsers[fixture.browser.key] == nil)
        }

        // Part B: Timeout path in a fresh pane so the close successor is the unpainted tab (not a previously painted tab).
        do {
            let paintClock = ManualClock()
            let owedClock = ManualClock()
            let fixture = try await makeFixture(host: "closing-timeout") { pane, services in
                pane.view.paintHold.clock = paintClock
                services.cache.owedHides.clock = owedClock
            }
            defer {
                fixture.unpainted.web.close()
                fixture.shown.end()
            }

            _ = fixture.pane.prepareClose([StripTabID(fixture.browser.key)])
            try #require(fixture.pane.stripModel.selectedID?.rawValue == fixture.unpainted.key)
            fixture.pane.showSelected()

            #expect(fixture.pane.view.paintHold.kept === fixture.chrome)
            #expect(!fixture.browser.page.isContentHidden)
            #expect(fixture.shown.services.cache.owedHides.owes(fixture.browser.key))
            #expect(fixture.shown.services.cache.browsers[fixture.browser.key] != nil)

            try await paintClock.waitForSleeper()
            paintClock.advance(by: PanePaintHold.limit)
            await Self.drainMain()
            #expect(fixture.pane.view.paintHold.kept == nil)
            #expect(fixture.browser.page.isContentHidden, "closing browser tab stayed visible past PanePaintHold.limit")
            #expect(!fixture.shown.services.cache.owedHides.owes(fixture.browser.key))
            #expect(fixture.shown.services.cache.browsers[fixture.browser.key] == nil)
        }
    }

    // MARK: 2. Closing / switching live Chromium browser tab -> cold pendingBrowser

    @Test func closingAndSwitchingLiveChromiumBrowserOntoColdPendingBrowserKeepsVisibleUntilReady() async throws {
        let p1 = DaemonPaneID(rawValue: 1)
        let closingSurface = SurfaceID(rawValue: 201)
        let keptSurface = SurfaceID(rawValue: 202)
        let standInClose = ProvisionalTab()
        let standInSwitch = ProvisionalTab()
        let tree = DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [
                ScreenSnapshot(id: 1, active: true, activePane: p1, layout: .leaf(p1), panes: [
                    PaneSnapshot(id: p1, tabs: [
                        TabSnapshot(surface: closingSurface, kind: .browser, title: "Closing Browser", url: "https://closing.example", browserRenderer: "frontend"),
                        standInClose.browser(url: "https://cold-after-close.example", engine: "webkit", profile: nil),
                        TabSnapshot(surface: keptSurface, kind: .browser, title: "Switching Browser", url: "https://switching.example", browserRenderer: "frontend"),
                        standInSwitch.browser(url: "https://cold-after-switch.example", engine: "webkit", profile: nil),
                    ]),
                ]),
            ]),
        ])
        let shown = try PaneCloseControllerTests.Shown(tree: tree)
        defer { shown.end() }

        let pane = try shown.controller(1)
        pane.setPresence(.visible)
        let store = shown.services.daemon.store
        let closingKey = try #require(store.tab(surface: closingSurface)?.id)
        let keptKey = try #require(store.tab(surface: keptSurface)?.id)
        let pendingCloseKey = standInClose.id
        let pendingSwitchKey = standInSwitch.id

        // Part A: Real prepareClose on a live Chromium browser tab onto a cold pendingBrowser.
        let closingMock = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://closing.example")))
        shown.services.cache.install(closingMock, for: closingKey)
        pane.applySelection(StripTabID(closingKey))
        pane.showSelected()
        await Self.drainMain()
        let chrome = try #require(pane.view.browserChrome.chrome)
        try #require(pane.view.content === chrome && !closingMock.isContentHidden)

        let prepared = try #require(pane.prepareClose([StripTabID(closingKey)]))
        try #require(pane.stripModel.selectedID?.rawValue == pendingCloseKey)
        pane.showSelected()
        try #require(shown.services.cache.pendingBrowsers.contains(pendingCloseKey))

        shown.services.cache.release(closingKey)
        #expect(pane.view.content === chrome && !chrome.isHidden, "outgoing browser chrome blanked while cold replacement initialized")
        #expect(!closingMock.isContentHidden, "live Chromium browser hid while waiting for cold pendingBrowser")
        #expect(shown.services.cache.owedHides.owes(closingKey))
        #expect(shown.services.cache.browsers[closingKey] != nil)

        await prepared.finish(false, false)
        for _ in 0..<5 where shown.services.cache.pendingBrowsers.contains(pendingCloseKey) {
            Self.turnRunLoop()
            await Self.drainMain()
        }
        try #require(!shown.services.cache.pendingBrowsers.contains(pendingCloseKey))
        pane.showSelected()
        await Self.drainMain()
        #expect(closingMock.isContentHidden, "closing browser stayed visible after cold replacement swapped in")
        #expect(!shown.services.cache.owedHides.owes(closingKey))
        #expect(shown.services.cache.browsers[closingKey] == nil)

        // Part B: Plain switch from a live Chromium browser tab onto a cold pendingBrowser.
        let keptMock = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://switching.example")))
        shown.services.cache.install(keptMock, for: keptKey)
        pane.applySelection(StripTabID(keptKey))
        pane.showSelected()
        await Self.drainMain()
        try #require(!keptMock.isContentHidden)

        pane.applySelection(StripTabID(pendingSwitchKey))
        pane.showSelected()
        try #require(shown.services.cache.pendingBrowsers.contains(pendingSwitchKey))
        #expect(!keptMock.isContentHidden, "switching to a cold pendingBrowser hid outgoing Chromium browser immediately")
        #expect(shown.services.cache.owedHides.owes(keptKey))

        for _ in 0..<5 where shown.services.cache.pendingBrowsers.contains(pendingSwitchKey) {
            Self.turnRunLoop()
            await Self.drainMain()
        }
        try #require(!shown.services.cache.pendingBrowsers.contains(pendingSwitchKey))
        pane.showSelected()
        await Self.drainMain()
        #expect(keptMock.isContentHidden)
        #expect(!shown.services.cache.owedHides.owes(keptKey))
    }

    // MARK: 3. Lone-pane accept still releases tab when PaneController tears down before whenApplied

    @Test func lonePaneAcceptReleasesTabEvenWhenPaneTearsDownBeforeWhenApplied() async throws {
        // Part A: Queue-level invariant when self is deallocated / awaitingDaemonPaneClose cleared before whenApplied fires.
        var deferredApplied: (@MainActor () -> Void)?
        var showCalls = 0
        var releasedKeys: [String] = []
        do {
            let queue = PaneHoldReleaseQueue()
            queue.awaitingDaemonPaneClose = true
            queue.settleClose(
                keys: ["lone-tab"],
                failed: false,
                unknown: false,
                tabExists: { _ in false },
                finishPaneClose: {},
                whenApplied: { deferredApplied = $0 },
                showSelected: { showCalls += 1 },
                release: { releasedKeys.append($0) }
            )
            queue.drainAll() // simulates teardown clearing awaitingDaemonPaneClose before whenApplied runs
        }
        try #require(deferredApplied != nil && releasedKeys.isEmpty)
        deferredApplied?()
        #expect(showCalls == 0, "torn-down pane must not call showSelected")
        #expect(releasedKeys == ["lone-tab"], "settleClose leaked tab release when pane tore down before whenApplied")

        // Part B: Real PaneController lone-pane prepareClose + teardown before prepared.finish settles.
        let shown = try PaneCloseControllerTests.Shown(tree: Self.singleTabTree())
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let onlyKey = try #require(store.tab(surface: SurfaceID(rawValue: 101))?.id)
        pane.showSelected()
        await Self.drainMain()
        try #require(shown.services.cache.existingTerminal(onlyKey) != nil)

        let prepared = try #require(pane.prepareClose([StripTabID(onlyKey)]))
        pane.showSelected()
        try #require(pane.holdReleases.awaitingDaemonPaneClose)

        // Daemon deletes the pane (tearing down controller) before `prepared.finish` runs.
        pane.teardown()
        await prepared.finish(false, false)
        await Self.drainMain()
        #expect(shown.services.cache.existingTerminal(onlyKey) == nil,
                "lone-pane teardown before settlement must still release the closed terminal")
    }

    // MARK: 4. outgoingDidLeave with real PaneParkableContent views preserves reparented views

    @Test func outgoingDidLeaveWithRealPaneParkableContentPreservesReparentedViews() throws {
        // Case A: BrowserChromeView (conforms to PaneParkableContent).
        do {
            let harness = TabSwitchNoBlankFrameTests.Pane()
            defer { harness.tearDown() }

            let liveTab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://parkable.example")))
            let outgoing = BrowserChromeView(tab: liveTab)
            outgoing.autoresizingMask = [.width, .height]
            harness.select(outgoing)
            let incoming = UnpaintedIncoming()
            harness.select(incoming)
            try #require(harness.pane.paintHold.kept === outgoing && incoming.alphaValue == 0)

            let otherHost = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            outgoing.autoresizingMask = [.width, .height]
            otherHost.addSubview(outgoing)

            #expect(incoming.alphaValue == 1)
            #expect(harness.pane.paintHold.kept == nil)
            #expect(outgoing.superview === otherHost)
            #expect(!outgoing.isHidden, "retireOrphans hid reparented BrowserChromeView inside willRemoveSubview")
            #expect(outgoing.autoresizingMask == [.width, .height], "retireOrphans wiped reparented view autoresizingMask")
            #expect(harness.pane.parked.isEmpty, "retireOrphans parked reparented view in old pane")
        }

        // Case B: AgentPaneView (conforms to PaneParkableContent).
        do {
            let harness = TabSwitchNoBlankFrameTests.Pane()
            defer { harness.tearDown() }

            let outgoing = try #require(AgentPaneView(
                model: AgentPaneModel(host: NoHost(), sessionId: "reparent-chat"),
                source: .bundled(URL(filePath: "/dev/null"))
            ))
            defer { outgoing.close() }
            outgoing.model.hasPainted = true
            outgoing.autoresizingMask = [.width, .height]
            harness.select(outgoing)
            let incoming = UnpaintedIncoming()
            harness.select(incoming)
            try #require(harness.pane.paintHold.kept === outgoing && incoming.alphaValue == 0)

            let otherHost = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            outgoing.autoresizingMask = [.width, .height]
            otherHost.addSubview(outgoing)

            #expect(incoming.alphaValue == 1)
            #expect(harness.pane.paintHold.kept == nil)
            #expect(outgoing.superview === otherHost)
            #expect(!outgoing.isHidden, "retireOrphans hid reparented AgentPaneView inside willRemoveSubview")
            #expect(outgoing.autoresizingMask == [.width, .height], "retireOrphans wiped reparented AgentPaneView autoresizingMask")
            #expect(harness.pane.parked.isEmpty, "retireOrphans parked reparented AgentPaneView in old pane")
        }
    }
}
