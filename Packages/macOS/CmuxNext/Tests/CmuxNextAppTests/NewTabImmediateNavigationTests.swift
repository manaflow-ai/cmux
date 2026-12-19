import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Opening or switching to a New Tab page must show its pane immediately on frame 0
/// alongside the `[+ New Tab]` pill in the horizontal top bar, never keeping the
/// outgoing browser tab (and its URL bar) frozen under `PanePaintHold` until the web
/// page finishes booting or redrawing.
@Suite(.serialized, .closesItsWindows, .inTreePagesOff)
@MainActor
struct NewTabImmediateNavigationTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func makeFile() throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "newtab-immediate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "index.html")
        try Data("<html><body>New Tab</body></html>".utf8).write(to: file)
        return (dir, file)
    }

    @Test(.timeLimit(.minutes(1)))
    func switchingFromBrowserToUnpaintedNewTabShowsImmediatelyWithoutPaintHold() throws {
        _ = NSApplication.shared
        let (dir, file) = try makeFile()
        defer { try? FileManager.default.removeItem(at: dir) }

        let newTab = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
            source: .bundled(file)
        ))
        defer { newTab.close() }
        try #require(newTab.awaitsFirstPaint, "fixture: unpainted New Tab page still reports awaitsFirstPaint")

        let browser = BrowserChromeView(
            tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        )
        let tabs = [TabItem(id: TabID("page"), title: "Example"), TabItem(id: TabID("new"), title: "New Tab")]
        let pane = PaneContentView(stripModel: TabStripModel(tabs: tabs), reveal: LaunchReveal(deadline: .zero))
        pane.browserPageStays = { _ in true }
        pane.frame = NSRect(x: 0, y: 0, width: 1200, height: 600)

        pane.show(browser)
        pane.needsLayout = true
        pane.layoutSubtreeIfNeeded()
        try #require(!browser.isHidden)

        pane.show(newTab)

        #expect(pane.paintHold.kept == nil, "New Tab must not keep the outgoing browser tab under PanePaintHold")
        #expect(browser.isHidden, "outgoing browser view must retire immediately on frame 0")
        #expect(pane.content === newTab && newTab.superview === pane.contentHost)
        #expect(newTab.alphaValue == 1, "New Tab view (including its native omnibar) must be visible on frame 0")
        #expect(!pane.paneFramesContent, "pane framing must switch immediately to New Tab")
    }

    @Test(.timeLimit(.minutes(1)))
    func switchingFromBrowserToUnpaintedChatStillHoldsUntilPainted() throws {
        _ = NSApplication.shared
        let (dir, file) = try makeFile()
        defer { try? FileManager.default.removeItem(at: dir) }

        let chat = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: nil),
            source: .bundled(file)
        ))
        defer { chat.close() }

        let browser = BrowserChromeView(
            tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        )
        let tabs = [TabItem(id: TabID("page"), title: "Example"), TabItem(id: TabID("chat"), title: "Chat")]
        let pane = PaneContentView(stripModel: TabStripModel(tabs: tabs), reveal: LaunchReveal(deadline: .zero))
        pane.browserPageStays = { _ in true }
        pane.frame = NSRect(x: 0, y: 0, width: 1200, height: 600)

        pane.show(browser)
        pane.show(chat)

        try #require(pane.paintHold.kept === browser, "unpainted non-New-Tab chat must still hold the outgoing browser tab")
        chat.model.markPainted()
        #expect(pane.paintHold.kept == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func browserTabLeftForUnpaintedNewTabHidesPageInSameTurn() throws {
        _ = NSApplication.shared
        let (dir, file) = try makeFile()
        defer { try? FileManager.default.removeItem(at: dir) }

        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        let identity = #"{"app":"cmux-tui","protocol":1,"session":"newtab-immediate-test","generation":"g1"}"#
        store.connectionState = .connected(try JSONDecoder().decode(DaemonIdentity.self, from: Data(identity.utf8)))
        let newTabSurface = SurfaceID(rawValue: 2)
        var newTabSnap = TabSnapshot(surface: newTabSurface, kind: .conversation, title: "New Tab")
        newTabSnap.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "local", session: nil))
        let snapshot = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [
            TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~"),
            newTabSnap,
        ])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [snapshot])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])]))
        let model = try #require(store.workspaces.first?.screens.first?.panes.first)
        let newTabKey = try #require(model.tabs.first { $0.surface == newTabSurface }?.id)
        let state = WindowState(record: try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8)))
        let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 500), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        window.contentView = pane.view
        window.orderFrontRegardless()
        pane.setPresence(.visible)

        let newTabView = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
            source: .bundled(file)
        ))
        let scoped = services.agentTabs.tabKey(newTabKey, machine: pane.daemon.machineID)
        services.agentTabs.views[scoped] = newTabView
        defer {
            pane.teardown()
            newTabView.close()
            window.close()
        }

        let local = LocalBrowserTab.make(url: URL(string: "https://github.example/pull/1"))
        let page = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: local.url))
        services.cache.install(page, for: local.id)
        state.localBrowserTabs[pane.paneKey].append(local)
        pane.syncStripFromStore()

        pane.applySelection(StripTabID(local.id))
        pane.showSelected()
        try #require(pane.currentTabKey == local.id && !page.isContentHidden)

        pane.applySelection(StripTabID(newTabKey))
        pane.showSelected()

        #expect(pane.view.paintHold.kept == nil, "New Tab switch must not hold the outgoing browser chrome")
        #expect(!services.cache.owedHides.owes(local.id), "outgoing browser page hide must settle in the same turn")
        #expect(page.isContentHidden, "outgoing browser page must hide in the same turn as switching to New Tab")
        #expect(pane.view.content === newTabView && newTabView.alphaValue == 1)
    }
}
