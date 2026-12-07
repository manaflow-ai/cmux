import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons
@testable import CmuxNextLayout
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Regression tests for Bug 2 (`Cmd+W` blanks the entire pane for ~0.5-3 s before recovering):
///
/// 1. Closing a terminal, browser, agent, or app-local internal-page tab in a surviving pane must
///    NEVER detach, hide, or blank the outgoing view while `PaneContentView.paintHold` holds it.
/// 2. Closing a tab while its cold replacement (terminal or provisional `pendingBrowsers` tab)
///    awaits presentation/creation must keep the outgoing view drawn until the replacement takes over.
/// 3. Closing the last tab of a zoomed tiled pane with siblings must optimistically unzoom + remove
///    the pane (sending a non-empty sibling focus topology and restoring zoom on refusal); closing
///    the last tab of a screen's lone pane must keep its content drawn until the daemon removes the
///    pane, confirms empty, or refuses.
/// 4. `PanePaintHold` must immediately reveal `incoming` if `outgoing` leaves `contentHost`
///    without re-entrantly retiring/mutating the leaving view; must defer descendant tab teardowns
///    inside a held workspace; and must never hold a blank/awaiting `BrowserChromeView`.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct ClosedTabStaysThroughPaintHoldTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
            throw AgentPaneHostError.daemonStopped
        }
    }

    final class UnpaintedIncoming: NSView, PaneFirstPaintGated {
        private var painted = false
        private var waiting: [() -> Void] = []
        var awaitsFirstPaint: Bool { !painted }

        func whenFirstPainted(_ body: @escaping () -> Void) {
            if painted { body() } else { waiting.append(body) }
        }

        func paint() {
            painted = true
            let callbacks = waiting
            waiting = []
            callbacks.forEach { $0() }
        }
    }

    final class TrackingView: NSView {
        private(set) var removeFromSuperviewCalls = 0
        override func removeFromSuperview() {
            removeFromSuperviewCalls += 1
            super.removeFromSuperview()
        }
    }

    final class TestInternalProvider: InternalPageProvider {
        let page: InternalPageID = .changelog
        let title = "Test Page"
        let symbol = "doc.text"
        var icon: IconName? { nil }
        private(set) var closedKeys: [String] = []

        func makeView(for key: String, in window: WindowController?) -> NSView {
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            v.wantsLayer = true
            return v
        }

        func tabClosed(_ key: String) {
            closedKeys.append(key)
        }
    }

    private static func drainMain() async {
        for _ in 0..<40 { await Task.yield() }
    }

    private static func turnRunLoop() {
        RunLoop.main.run(mode: .default, before: .distantPast)
    }

    private static func twoTabSinglePaneTree(closingFirst: Bool = false) -> DaemonTree {
        let p1 = DaemonPaneID(rawValue: 1)
        let s1 = SurfaceID(rawValue: 101), s2 = SurfaceID(rawValue: 102)
        let firstTab = TabSnapshot(surface: s1, title: "First")
        let closingTab = TabSnapshot(surface: s2, title: "Closing")
        let pane = PaneSnapshot(id: p1, tabs: closingFirst ? [closingTab, firstTab] : [firstTab, closingTab])
        let screen = ScreenSnapshot(id: 1, active: true, activePane: p1, layout: .leaf(p1), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    private static func singleTabSinglePaneTree() -> DaemonTree {
        let p1 = DaemonPaneID(rawValue: 1)
        let s1 = SurfaceID(rawValue: 101)
        let pane = PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "Only")])
        let screen = ScreenSnapshot(id: 1, active: true, activePane: p1, layout: .leaf(p1), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    private static func zoomedThreePaneSplitTree(zoomed: UInt64 = 2) -> DaemonTree {
        let p1 = DaemonPaneID(rawValue: 1), p2 = DaemonPaneID(rawValue: 2), p3 = DaemonPaneID(rawValue: 3)
        let layout: LayoutNode = .split(
            id: SplitID(rawValue: 10),
            resourceID: ResourceID(rawValue: "s10"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .split(
                id: SplitID(rawValue: 11),
                resourceID: ResourceID(rawValue: "s11"),
                direction: .down,
                ratio: 0.5,
                a: .leaf(p2),
                b: .leaf(p3)
            )
        )
        let screen = ScreenSnapshot(
            id: 1,
            active: true,
            activePane: DaemonPaneID(rawValue: zoomed),
            zoomedPane: DaemonPaneID(rawValue: zoomed),
            layout: layout,
            panes: [
                PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 101), title: "One")]),
                PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 201), title: "Zoomed")]),
                PaneSnapshot(id: p3, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 301), title: "Three")]),
            ]
        )
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    // MARK: 1. Terminal tab held by PaneContentView.paintHold

    @Test func closingTerminalInSurvivingPaneStaysDrawnThroughPaintHold() async throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.twoTabSinglePaneTree())
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let closingKey = try #require(store.tab(surface: SurfaceID(rawValue: 102))?.id)
        pane.applySelection(StripTabID(closingKey))
        pane.showSelected()
        await Self.drainMain()

        let outgoing = try #require(pane.view.content, "fixture: closing terminal is shown")
        try #require(shown.services.cache.existingTerminal(closingKey) != nil)

        // Incoming replacement awaits first paint: PaneContentView keeps outgoing in paintHold.
        let incoming = UnpaintedIncoming()
        pane.view.show(incoming)
        pane.view.layoutSubtreeIfNeeded()
        try #require(pane.view.paintHold.kept === outgoing && incoming.alphaValue == 0)

        // Cmd+W's reply / gone-tab watch releases the closing tab while paintHold is active.
        shown.services.cache.withdraw(closingKey, by: pane)
        shown.services.cache.release(closingKey)

        #expect(outgoing.superview === pane.view.contentHost && !outgoing.isHidden,
                "closing terminal was torn out of contentHost while paintHold still hid incoming (blank pane)")
        #expect(shown.services.cache.existingTerminal(closingKey) != nil,
                "closing terminal closed before paintHold ended")
        #expect(incoming.alphaValue == 0)

        // Once incoming paints, the hold releases cleanly and tears down the closed terminal.
        incoming.paint()
        await Self.drainMain()
        #expect(incoming.alphaValue == 1)
        #expect(outgoing.superview == nil)
        #expect(shown.services.cache.existingTerminal(closingKey) == nil)
    }

    // MARK: 2. Browser tab held by PaneContentView.paintHold + BrowserTabRetirement deferral

    @Test func closingBrowserTabInSurvivingPaneStaysDrawnThroughPaintHold() async throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.twoTabSinglePaneTree())
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let closingKey = try #require(store.tab(surface: SurfaceID(rawValue: 102))?.id)

        let browserTab = DeferredBrowserTab(id: .random(), engine: .webkit, url: URL(string: "https://example.com/live"), title: "Live")
        _ = shown.services.cache.install(browserTab, for: closingKey)
        let entry = try #require(shown.services.cache.browsers[closingKey])
        let chrome = pane.view.browserChrome.bind(entry.tab, state: entry.state)
        shown.services.cache.present(closingKey, by: pane, presence: .visible)
        pane.view.show(chrome)
        pane.view.layoutSubtreeIfNeeded()
        try #require(chrome.shows(entry.state) && chrome.tab === entry.tab)

        let incoming = UnpaintedIncoming()
        pane.view.show(incoming)
        pane.view.layoutSubtreeIfNeeded()
        try #require(pane.view.paintHold.kept === chrome && incoming.alphaValue == 0)

        // Release the closing browser tab while paintHold holds its chrome.
        shown.services.cache.withdraw(closingKey, by: pane)
        shown.services.cache.release(closingKey)

        #expect(chrome.superview === pane.view.contentHost && !chrome.isHidden,
                "closing browser chrome left contentHost while paintHold hid incoming")
        #expect(chrome.shows(entry.state) && chrome.tab === entry.tab,
                "BrowserTabRetirement blanked chrome.tab while paintHold was still holding it")
        #expect(shown.services.cache.browsers[closingKey] != nil)

        // Once incoming paints, deferred release + browser teardown run cleanly.
        // PaneContentView parks its reusable BrowserChromeView hidden in contentHost.
        incoming.paint()
        await Self.drainMain()
        #expect(incoming.alphaValue == 1)
        #expect(chrome.isHidden && !chrome.shows(entry.state))
        #expect(shown.services.cache.browsers[closingKey] == nil)
    }

    // MARK: 3. Real Cmd+W on app-local internal page via prepareClose + PaintHoldHosting

    @Test func closingAppLocalInternalPageViaPrepareCloseKeepsPageDrawnUntilReplacementShows() async throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.singleTabSinglePaneTree())
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let terminalKey = try #require(store.tab(surface: SurfaceID(rawValue: 101))?.id)
        #expect(pane.view is PaintHoldHosting, "PaneContentView must conform to PaintHoldHosting")

        let provider = TestInternalProvider()
        shown.services.pages.register(provider)
        let pageKey = shown.services.pages.open(.changelog, in: pane.paneKey, of: store)
        pane.apply(pane.snapshot())
        pane.applySelection(StripTabID(pageKey))
        pane.showSelected()
        await Self.drainMain()

        let pageView = try #require(shown.services.pages.existingView(pageKey))
        try #require(pane.view.content === pageView && pane.currentTabKey == pageKey)
        // Make the sibling terminal cold (as if hibernated / unvisited) before closing the local page.
        shown.services.cache.withdraw(terminalKey, by: pane)
        shown.services.cache.release(terminalKey)
        try #require(shown.services.cache.existingTerminal(terminalKey) == nil, "fixture: replacement terminal is cold")

        // Real Cmd+W close path via `prepareClose` (no daemon command for local tab -> returns nil):
        // selection moves to cold `terminalKey`, while `pageView` MUST stay drawn until `showSelected()`.
        _ = pane.prepareClose([StripTabID(pageKey)])

        #expect(pane.stripModel.selectedID?.rawValue == terminalKey)
        #expect(pane.currentTabKey == pageKey)
        #expect(pageView.superview === pane.view.contentHost && !pageView.isHidden,
                "real prepareClose on app-local internal page detached view before cold replacement showed")
        #expect(provider.closedKeys.isEmpty, "provider teardown must wait until replacement takes over")

        // Once the next display frame presents the replacement terminal, the local page tears down cleanly.
        pane.showSelected()
        await Self.drainMain()
        #expect(pane.currentTabKey == terminalKey)
        #expect(pageView.superview == nil)
        #expect(provider.closedKeys == [pageKey])
    }

    // MARK: 3b. Agent tab held by PaneContentView.paintHold

    @Test func closingAgentTabInSurvivingPaneStaysDrawnThroughPaintHold() async throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.twoTabSinglePaneTree())
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let closingKey = try #require(store.tab(surface: SurfaceID(rawValue: 102))?.id)
        let chat = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), sessionId: "closing-chat"),
            source: .bundled(URL(filePath: "/dev/null"))
        ))
        defer { chat.close() }
        chat.model.hasPainted = true

        let scopedKey = AgentTabKey(machine: pane.daemon.machineID, key: closingKey)
        shown.services.agentTabs.views[scopedKey] = chat
        pane.view.show(chat)
        pane.view.paintHold.end()
        pane.view.layoutSubtreeIfNeeded()

        let incoming = UnpaintedIncoming()
        pane.view.show(incoming)
        pane.view.layoutSubtreeIfNeeded()
        try #require(pane.view.paintHold.kept === chat && incoming.alphaValue == 0)

        shown.services.agentTabs.release(closingKey, machine: pane.daemon.machineID)

        #expect(chat.superview === pane.view.contentHost && !chat.isHidden,
                "closing agent view was detached while paintHold still hid incoming")
        #expect(shown.services.agentTabs.existingView(closingKey, machine: pane.daemon.machineID) === chat,
                "AgentTabStore released the closing view before paintHold ended")

        incoming.paint()
        await Self.drainMain()
        #expect(incoming.alphaValue == 1)
        #expect(chat.superview == nil)
        #expect(shown.services.agentTabs.existingView(closingKey, machine: pane.daemon.machineID) == nil)
    }

    // MARK: 4. Cold terminal replacement waiting for next display frame (presentation budget)

    @Test func closingTabWhileColdReplacementWaitsForShowSelectedKeepsOutgoingDrawn() async throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.twoTabSinglePaneTree(closingFirst: true))
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let keptKey = try #require(store.tab(surface: SurfaceID(rawValue: 101))?.id)
        let closingKey = try #require(store.tab(surface: SurfaceID(rawValue: 102))?.id)

        pane.applySelection(StripTabID(closingKey))
        pane.showSelected()
        await Self.drainMain()
        let outgoing = try #require(pane.view.content)
        try #require(pane.currentTabKey == closingKey)
        try #require(shown.services.cache.existingTerminal(keptKey) == nil, "fixture: replacement tab 1 is cold")

        let prepared = try #require(pane.prepareClose([StripTabID(closingKey)]))
        try #require(pane.stripModel.selectedID?.rawValue == keptKey)
        try #require(pane.currentTabKey == closingKey, "fixture: replacement has not swapped in yet")

        // Daemon echo / gone-tab watch releases tab 2 BEFORE the next frame runs showSelected().
        shown.services.cache.release(closingKey)

        #expect(outgoing.superview === pane.view.contentHost && !outgoing.isHidden,
                "closing tab left contentHost before cold replacement swapped in (blank frame)")
        #expect(shown.services.cache.existingTerminal(closingKey) != nil,
                "closing tab released before replacement was shown")

        // Next display frame presents tab 1 and drains the deferred release of tab 2.
        pane.showSelected()
        await prepared.finish(false, false)
        await Self.drainMain()
        #expect(pane.currentTabKey == keptKey)
        #expect(shown.services.cache.existingTerminal(closingKey) == nil)
        #expect(shown.services.cache.existingTerminal(keptKey) != nil)
    }

    // MARK: 5. Real Cmd+W closing terminal onto a REAL cold provisional browser (pendingBrowsers)

    @Test func closingTerminalOntoRealPendingBrowserKeepsOutgoingDrawnUntilBrowserReady() async throws {
        // Part A: Blank / awaiting BrowserChromeView must NEVER be held by PanePaintHold.
        let blank = DeferredBrowserTab(id: .random(), engine: .webkit, url: nil, title: nil)
        let blankChrome = BrowserChromeView(tab: blank)
        let incoming = UnpaintedIncoming()
        #expect(!PanePaintHold.holds(incoming, replacing: blankChrome),
                "PanePaintHold.holds must return false when BrowserChromeView holds a blank tab")
        let live = DeferredBrowserTab(id: .random(), engine: .webkit, url: URL(string: "https://example.com"), title: "Live")
        let paneChrome = BrowserPaneChrome()
        let awaitingChrome = paneChrome.bind(live, state: BrowserChromeTabState())
        awaitingChrome.awaitNewTab()
        try #require(awaitingChrome.isAwaitingTab, "fixture: bound chrome entered awaiting-tab state")
        #expect(!PanePaintHold.holds(incoming, replacing: awaitingChrome),
                "PanePaintHold.holds must return false when BrowserChromeView is awaiting a new tab")

        // Part B: Real provisional stand-in browser tab naturally enters `pendingBrowsers` on `showSelected()`.
        let standIn = ProvisionalTab()
        let pendingBrowserSnapshot = standIn.browser(url: "https://example.com/cold", engine: "webkit", profile: nil)
        let p1 = DaemonPaneID(rawValue: 1)
        let closingSurface = SurfaceID(rawValue: 102)
        let tree = DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [
                ScreenSnapshot(id: 1, active: true, activePane: p1, layout: .leaf(p1), panes: [
                    PaneSnapshot(id: p1, tabs: [
                        TabSnapshot(surface: closingSurface, title: "Closing Terminal"),
                        pendingBrowserSnapshot,
                    ]),
                ]),
            ]),
        ])
        let shown = try PaneCloseControllerTests.Shown(tree: tree)
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let closingKey = try #require(store.tab(surface: closingSurface)?.id)
        let pendingKey = standIn.id

        // Show closing terminal first; browser chrome does not exist yet.
        pane.applySelection(StripTabID(closingKey))
        pane.showSelected()
        await Self.drainMain()
        let outgoing = try #require(pane.view.content)
        try #require(pane.view.browserChrome.chrome == nil)
        try #require(shown.services.cache.existingTerminal(closingKey) != nil)

        // Real Cmd+W closes the terminal; selection moves to the cold provisional browser tab.
        let prepared = try #require(pane.prepareClose([StripTabID(closingKey)]))
        try #require(pane.stripModel.selectedID?.rawValue == pendingKey)

        // Presentation runs while the stand-in browser defers creation (naturally populating `pendingBrowsers`).
        pane.showSelected()
        try #require(shown.services.cache.pendingBrowsers.contains(pendingKey),
                     "fixture: provisional browser tab entered pendingBrowsers via real TabContentCache")

        // Even when `release(closingKey)` runs immediately while `pendingKey` is still pending,
        // `outgoing` MUST stay drawn in `contentHost` (never blanked!).
        shown.services.cache.release(closingKey)
        #expect(pane.view.content === outgoing && outgoing.superview === pane.view.contentHost && !outgoing.isHidden,
                "closing terminal was blanked while cold pendingBrowser replacement had not created yet")
        #expect(shown.services.cache.existingTerminal(closingKey) != nil,
                "closing terminal torn down while still covering pendingBrowser")

        // Once the browser finishes creating (AfterFrameCommit fires on next run-loop turn) and `showSelected()` swaps it in,
        // the closing terminal releases cleanly.
        await prepared.finish(false, false)
        for _ in 0..<5 where shown.services.cache.pendingBrowsers.contains(pendingKey) {
            Self.turnRunLoop()
            await Self.drainMain()
        }
        try #require(!shown.services.cache.pendingBrowsers.contains(pendingKey), "fixture: stand-in browser finished waiting for frame")
        pane.showSelected()
        await Self.drainMain()
        #expect(shown.services.cache.existingTerminal(closingKey) == nil,
                "held outgoing terminal must release once pendingBrowser is replaced")
    }

    // MARK: 6. Zoomed 3-pane split last-tab close optimistically unzooms, updates focus, restores on refusal

    @Test func closingLastTabOfZoomedPaneOptimisticallyUnzoomsWithNonEmptyTopologyAndRestoresOnRefusal() async throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.zoomedThreePaneSplitTree(zoomed: 2))
        defer { shown.end() }

        let zoomedPane = try shown.controller(2)
        let sibling1 = try shown.key(1)
        let zoomedKey = try shown.key(2)
        let sibling3 = try shown.key(3)
        try shown.focus(2)
        try #require(shown.content.layoutModel.screens.first?.zoomed == true)

        let close = try #require(zoomedPane.showPaneClose(),
                                 "closing a zoomed pane with siblings must optimistically unzoom and close")
        let screenAfterClose = try #require(shown.content.layoutModel.screens.first)
        #expect(!screenAfterClose.zoomed, "screen must unzoom when closing the zoomed pane")
        #expect(screenAfterClose.layout.contains(LayoutPaneID(sibling1)))
        #expect(screenAfterClose.layout.contains(LayoutPaneID(sibling3)))
        #expect(!screenAfterClose.layout.contains(LayoutPaneID(zoomedKey)))
        let topologyAfterClose = shown.content.focus.currentState().topology
        #expect(topologyAfterClose.contains(pane: sibling1) && topologyAfterClose.contains(pane: sibling3),
                "focus topology after unzoom+close must contain surviving siblings, never an empty topology")
        #expect(shown.content.focus.state.pane == sibling1 || shown.content.focus.state.pane == sibling3,
                "focus must land on a surviving sibling")

        // If the daemon refuses the close, the zoomed pane and zoom state must restore cleanly.
        zoomedPane.finishPaneClose(close, failed: true)
        let screenAfterRefusal = try #require(shown.content.layoutModel.screens.first)
        #expect(screenAfterRefusal.zoomed, "refused close must restore zoomed state")
        #expect(screenAfterRefusal.layout.contains(LayoutPaneID(zoomedKey)))
    }

    // MARK: 7. Screen's lone pane last-tab close: stays drawn on wait, restores on refusal, releases on accept

    @Test func closingLastTabOfScreensOnlyPaneKeepsContentDrawnUntilDaemonResolves() async throws {
        let shown = try PaneCloseControllerTests.Shown(tree: Self.singleTabSinglePaneTree())
        defer { shown.end() }

        let pane = try shown.controller(1)
        let store = shown.services.daemon.store
        let onlyKey = try #require(store.tab(surface: SurfaceID(rawValue: 101))?.id)
        pane.showSelected()
        await Self.drainMain()

        let outgoing = try #require(pane.view.content, "fixture: lone pane shows its terminal")
        try #require(pane.currentTabKey == onlyKey)

        // Cmd+W on the screen's only tab/pane: showPaneClose() returns nil (daemon decides).
        let prepared = try #require(pane.prepareClose([StripTabID(onlyKey)]))
        pane.showSelected()
        shown.services.cache.release(onlyKey)
        await Self.drainMain()

        #expect(pane.view.content === outgoing && outgoing.superview === pane.view.contentHost && !outgoing.isHidden,
                "lone pane blanked via view.show(nil) while waiting for daemon to remove the pane")
        #expect(shown.services.cache.existingTerminal(onlyKey) != nil,
                "lone pane released its terminal before daemon resolved")

        // Case A: Daemon refuses -> content stays intact.
        await prepared.finish(true, false)
        await Self.drainMain()
        #expect(shown.services.cache.existingTerminal(onlyKey) != nil)
        #expect(outgoing.superview === pane.view.contentHost)

        // Case B: Daemon accepts without destroying the pane (offline daemon -> whenApplied runs immediately) ->
        // the closed terminal releases cleanly (no permanent leak!).
        let preparedAccept = try #require(pane.prepareClose([StripTabID(onlyKey)]))
        pane.showSelected()
        #expect(pane.view.content === outgoing && outgoing.superview === pane.view.contentHost)
        await preparedAccept.finish(false, false)
        await Self.drainMain()
        #expect(shown.services.cache.existingTerminal(onlyKey) == nil,
                "accepted lone-pane close must release terminal once daemon settles")
    }

    // MARK: 8. PanePaintHold safety invariant: outgoing leaving host reveals incoming without re-entrancy

    @Test func panePaintHoldImmediatelyRevealsIncomingWithoutReentrantRetireWhenOutgoingLeaves() {
        let harness = TabSwitchNoBlankFrameTests.Pane()
        defer { harness.tearDown() }

        let outgoing = TrackingView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        outgoing.autoresizingMask = [.width, .height]
        harness.select(outgoing)
        let incoming = UnpaintedIncoming()
        harness.select(incoming)
        #expect(harness.pane.paintHold.kept === outgoing && incoming.alphaValue == 0)

        // Reparent outgoing into another host (the real cross-pane move pattern that triggers `willRemoveSubview`).
        let otherHost = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        outgoing.autoresizingMask = [.width, .height]
        otherHost.addSubview(outgoing)

        #expect(incoming.alphaValue == 1, "incoming stayed at alphaValue=0 after outgoing left contentHost (blank pane!)")
        #expect(harness.pane.paintHold.kept == nil)
        #expect(outgoing.removeFromSuperviewCalls == 0,
                "outgoingDidLeave must NOT re-entrantly call removeFromSuperview inside willRemoveSubview")
        #expect(outgoing.superview === otherHost && !outgoing.isHidden,
                "reparented outgoing view must NOT be hidden/parked by old pane's paintHold")
        #expect(outgoing.autoresizingMask == [.width, .height],
                "reparented outgoing view must keep its new autoresizingMask")
    }

    // MARK: 9. Workspace-level PaintHold defers descendant tab teardown until swap finishes

    @Test func workspacePaintHoldDefersDescendantTabViewTeardown() {
        final class FakeWorkspaceHost: NSView, PaintHoldHosting {
            let paintHold = PanePaintHold(owner: "workspace-test")
        }

        let host = FakeWorkspaceHost(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let outgoingWorkspace = NSView(frame: host.bounds)
        let nestedTabView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        outgoingWorkspace.addSubview(nestedTabView)
        host.addSubview(outgoingWorkspace)

        let incomingWorkspace = UnpaintedIncoming(frame: host.bounds)
        host.addSubview(incomingWorkspace)
        host.paintHold.begin(outgoing: outgoingWorkspace, incoming: incomingWorkspace, in: host, release: { $0.removeFromSuperview() })

        var toreDown = false
        let deferred = nestedTabView.deferredPastPaintHold { toreDown = true }
        #expect(deferred, "tab view nested inside a held outgoing workspace must defer teardown past WindowRootView.paintHold")
        #expect(!toreDown)

        incomingWorkspace.paint()
        #expect(toreDown, "deferred tab teardown must run once workspace paintHold ends")
    }
}
