import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextControl
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Cmd-T from a chat or a browser tab with a New Tab page ready (films of 2026-12-08): the page's picture showed for
/// one or two refreshes, then the page area was empty for one to three, then the live page came. The page moves into
/// its pane over a picture the pane draws under its content (`AgentPaneView.coverMove`), and waits out of sight until
/// it drew its frame there. A new tab shows as a provisional tab until the store has its tab, which replaces it under
/// another id (`AgentTabs.tabCreated`): the pane then shows the same page under that id. `PaneController.showSelected`
/// cleared the pane's picture whenever the id it shows changed, so the reply took the picture, and nothing drew it
/// again for a page that had painted before. The picture belongs to the page, not to the id: it stays through that
/// swap, and still goes when another tab shows.
@Suite(.serialized, .closesItsWindows)
@MainActor struct PaneKeepsItsPictureThroughTheStoresSwapTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let realTab = "tab_picture_through_swap_real"
    private static let made = SurfaceID(rawValue: 3)

    /// One pane: two terminals, and the store's chat tab when `withChat`.
    private static func tree(withChat: Bool) -> DaemonTree {
        var tabs = [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~"), TabSnapshot(surface: SurfaceID(rawValue: 2), title: "~")]
        if withChat {
            var chat = TabSnapshot(surface: made, tabResourceID: ResourceID(rawValue: realTab), kind: .conversation,
                                   title: "chat", browserRenderer: "frontend")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", session: nil, harness: nil))
            tabs.append(chat)
        }
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: tabs)
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func picture(_ size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.textBackgroundColor.setFill()
            rect.fill()
            return true
        }
    }

    @Test(.timeLimit(.minutes(1))) func thePictureUnderAPageStaysWhenTheStoresTabReplacesItsProvisionalTab() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        let identity = #"{"app":"cmux-tui","protocol":1,"session":"picture-through-swap-test","generation":"g1"}"#
        store.connectionState = .connected(try JSONDecoder().decode(DaemonIdentity.self, from: Data(identity.utf8)))
        store.apply(snapshot: Self.tree(withChat: false))
        let model = try #require(store.workspaces.first?.screens.first?.panes.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
        defer { pane.teardown() }
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 500), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        window.contentView = pane.view
        window.orderFrontRegardless()
        pane.syncStripFromStore()
        pane.view.layoutSubtreeIfNeeded()

        let directory = FileManager.default.temporaryDirectory.appending(path: "picture-through-swap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)
        let page = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "s-picture-swap"), source: .bundled(file),
                                              pageHost: true, chromium: nil))
        defer { page.close() }
        // A page that drew before (one taken from the pool): the pane draws no last page for it when it shows.
        page.model.markPainted()
        let machine = pane.daemon.machineID
        let provisional = ProvisionalTab()
        let provisionalKey = AgentTabKey(machine: machine, key: provisional.id), realKey = AgentTabKey(machine: machine, key: Self.realTab)
        services.agentTabs.views[provisionalKey] = page
        defer {
            services.agentTabs.views[provisionalKey] = nil
            services.agentTabs.views[realKey] = nil
        }
        let ref = ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", session: nil, harness: nil))
        let transaction = ClientTransactionID.generate()
        store.intend(.createTab(pane: model.handle, provisional: provisional.conversation(ref)), transaction: transaction)
        pane.selectWhenReported(surface: provisional.surface)
        try #require(pane.currentTabKey == provisional.id, "the pane does not show the provisional tab")
        try #require(pane.view.content === page, "the pane does not show the page")

        // What covers the page's move into the pane: its picture, under the content, until the page drew there.
        pane.view.showLaunchImage(Self.picture(pane.view.contentHost.bounds.size))
        let picture = try #require(pane.view.launchImageView, "the pane drew no picture")

        // The store answers: the page and the selection move to the store's tab, which replaces the provisional one.
        services.agentTabs.tabCreated(provisional.id, as: AgentTabCreated(key: Self.realTab, surface: Self.made), machine: machine)
        pane.selectWhenReported(surface: Self.made)
        ProvisionalTab.created(transaction, surface: Self.made, in: store)
        store.apply(snapshot: Self.tree(withChat: true))
        try #require(store.tab(surface: Self.made)?.id == Self.realTab, "the store does not list the tab")
        pane.showSelected()
        let start = ContinuousClock.now
        while pane.currentTabKey != Self.realTab, ContinuousClock.now < start.advanced(by: .milliseconds(300)) {
            try await Task.sleep(for: .milliseconds(4))
        }
        try #require(pane.currentTabKey == Self.realTab, "the pane never showed the store's tab (it shows \(pane.currentTabKey ?? "nothing"))")
        try #require(pane.view.content === page, "the store's tab does not show the page")
        #expect(pane.view.launchImageView === picture,
                "the store's tab took its own page's picture away: the pane shows its ground until the page draws")

        // Another tab is not this picture's page: under it the picture goes, as before.
        if pane.view.launchImageView == nil { pane.view.showLaunchImage(Self.picture(pane.view.contentHost.bounds.size)) }
        let other = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "s-picture-swap-other"), source: .bundled(file),
                                               pageHost: true, chromium: nil))
        defer { other.close() }
        other.model.markPainted()
        let second = ProvisionalTab()
        let secondKey = AgentTabKey(machine: machine, key: second.id)
        services.agentTabs.views[secondKey] = other
        defer { services.agentTabs.views[secondKey] = nil }
        store.intend(.createTab(pane: model.handle, provisional: second.conversation(ref)), transaction: ClientTransactionID.generate())
        pane.selectWhenReported(surface: second.surface)
        try #require(pane.currentTabKey == second.id, "the pane does not show the second tab")
        #expect(pane.view.launchImageView == nil, "another tab shows over the first tab's picture")
    }
}
