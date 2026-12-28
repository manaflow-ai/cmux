import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Wave 3 macOS instant-reuse regressions:
/// 1. `takeConnectedSpare` settles closed untouched New Tab pages waiting in `parked.returns` before
///    reporting the pool empty or unready, so clicking a chat right after `Cmd+W` adopts in place.
/// 2. `take` (Cmd-T / Cmd-D) settles `parked.returns` and prefers a painted returned page over an
///    unpainted replacement spare still loading.
/// 3. `NewTabPage.split` (Cmd-D) reuses an untouched hidden idle New Tab page before consuming the
///    1-slot spare pool, keeping the spare warm for the next rapid Cmd-D / Cmd-T / chat open.
@MainActor @Suite(.serialized, .closesItsWindows)
struct NewTabSpareReturnAndSplitReuseTests {
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "spare-reuse-ws"), name: "reuse", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "spare-reuse-ws"), index: 0)])
        return tree
    }

    private static func identityWithSplit() throws -> DaemonIdentity {
        let caps = [DaemonCapability.agentSessionTabs, .conversationTabSplit, .splitClientKeys, .splitClientSplitID]
            .map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":[\#(caps)]}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    private static func makeHarness() async throws -> (
        services: AppServices,
        controller: WindowController,
        window: NSWindow,
        pane: PaneController,
        html: URL,
        folder: URL
    ) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try Self.identityWithSplit()
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["spare-reuse-ws"], frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        for _ in 0..<200 where controller.workspaceContent?.panes.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        let content = try #require(controller.workspaceContent)
        content.contentView.layoutSubtreeIfNeeded()
        let window = try #require(controller.window)
        let pane = try #require(content.panes.values.first)
        let folder = FileManager.default.temporaryDirectory.appending(path: "spare-reuse-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let html = folder.appending(path: "index.html")
        try Data("<html><body>New Tab spare fixture</body></html>".utf8).write(to: html)
        return (services, controller, window, pane, html, folder)
    }

    private static func makePage(services: AppServices, html: URL, painted: Bool, connected: Bool) throws -> AgentPaneView {
        let model = AgentPaneModel(host: services.agentTabs.host, newTab: NewTabPage.sparePage(services))
        let view = try #require(AgentPaneView(model: model, source: .bundled(html)))
        if painted {
            model.hasHandshake = true
            model.markPainted()
        }
        if connected {
            model.hasHandshake = true
            model.markPainted()
            model.clientReady = true
        }
        return view
    }

    @Test(.timeLimit(.minutes(2)))
    func takeConnectedSpareSettlesReturnedConnectedPage() async throws {
        let h = try await Self.makeHarness()
        let pool = h.services.newTabSpares
        var views: [AgentPaneView] = []
        defer {
            pool.makeSpare = nil
            pool.dropAll()
            views.forEach { $0.close() }
            h.controller.teardown()
            h.controller.window?.close()
            try? FileManager.default.removeItem(at: h.folder)
        }
        pool.retarget(h.window)
        pool.start()
        pool.dropAll()
        #expect(pool.capacity == 1)

        // Simulate a closed untouched connected New Tab page waiting in `parked.returns` (still hidden in its pane).
        let returned = try Self.makePage(services: h.services, html: h.html, painted: true, connected: true)
        views.append(returned)
        returned.frame = h.pane.view.contentHost.bounds
        returned.isHidden = true
        h.pane.view.contentHost.addSubview(returned)
        #expect(pool.recycle(returned, atRest: true))
        #expect(pool.spares.isEmpty, "setup: returned page waits in parked.returns before quiet settle")
        #expect(pool.parked.returns.pending() == 1)

        // Opening an existing chat right after Cmd-W must settle `parked.returns` and adopt the connected page.
        let adopted = h.services.agentTabs.takeConnectedSpare?()
        #expect(adopted === returned, "takeConnectedSpare missed a connected page waiting in parked.returns")
    }

    @Test(.timeLimit(.minutes(2)))
    func takeAndTakeConnectedSparePreferReadyReturnedPageOverUnpaintedSpare() async throws {
        let h = try await Self.makeHarness()
        let pool = h.services.newTabSpares
        var views: [AgentPaneView] = []
        defer {
            pool.makeSpare = nil
            pool.dropAll()
            views.forEach { $0.close() }
            h.controller.teardown()
            h.controller.window?.close()
            try? FileManager.default.removeItem(at: h.folder)
        }
        pool.retarget(h.window)
        pool.start()
        pool.dropAll()
        pool.parked.park(in: try #require(h.window.contentView), forPage: true)

        // An unpainted replacement spare is loading in `slot`, while a painted connected closed page waits in `parked.returns`.
        let unpainted = try Self.makePage(services: h.services, html: h.html, painted: false, connected: false)
        views.append(unpainted)
        unpainted.frame = pool.parking.bounds
        pool.parking.addSubview(unpainted)
        pool.slot.parked(unpainted)
        #expect(pool.spares.count == 1)

        let returnedConnected = try Self.makePage(services: h.services, html: h.html, painted: true, connected: true)
        views.append(returnedConnected)
        returnedConnected.frame = h.pane.view.contentHost.bounds
        returnedConnected.isHidden = true
        h.pane.view.contentHost.addSubview(returnedConnected)
        #expect(pool.recycle(returnedConnected, atRest: true))
        #expect(pool.parked.returns.pending() == 1)

        // 1. Existing chat open prefers the connected returned page over reporting `.unready` for the loading spare.
        let forChat = h.services.agentTabs.takeConnectedSpare?()
        #expect(forChat === returnedConnected, "takeConnectedSpare returned nil instead of settling connected returned page")
        #expect(pool.spares.count == 1 && pool.spares.first === unpainted, "unpainted spare must remain parked to finish loading")

        // 2. Cmd-T / Cmd-D `take` also settles a painted returned page instead of handing out the unpainted loading spare.
        let returnedPainted = try Self.makePage(services: h.services, html: h.html, painted: true, connected: false)
        views.append(returnedPainted)
        returnedPainted.frame = h.pane.view.contentHost.bounds
        returnedPainted.isHidden = true
        h.pane.view.contentHost.addSubview(returnedPainted)
        #expect(pool.recycle(returnedPainted, atRest: true))

        let forNewTab = pool.take(for: h.window, size: nil)?.view
        #expect(forNewTab === returnedPainted, "take handed out an unpainted spare while a painted returned page was waiting")
        #expect(pool.spares.count == 1 && pool.spares.first === unpainted, "unpainted spare must remain parked to finish loading")
    }

    @Test(.timeLimit(.minutes(2)))
    func splitReusesUntouchedIdlePageWithoutConsumingSparePool() async throws {
        let h = try await Self.makeHarness()
        let pool = h.services.newTabSpares
        let tabs = h.services.agentTabs
        var views: [AgentPaneView] = []
        defer {
            pool.makeSpare = nil
            pool.dropAll()
            views.forEach { $0.close() }
            h.controller.teardown()
            h.controller.window?.close()
            try? FileManager.default.removeItem(at: h.folder)
        }
        tabs.localHost = "install:split-reuse-test"
        tabs.holdsTabs = { _ in true }
        tabs.reachable = { _ in true }
        tabs.create = { _, _, _, _, _, _ in
            try await Task.sleep(for: .seconds(5))
            throw CancellationError()
        }
        pool.retarget(h.window)
        pool.start()
        pool.dropAll()
        pool.parked.park(in: try #require(h.window.contentView), forPage: true)

        // Park 1 painted spare in the 1-slot pool.
        let spare = try Self.makePage(services: h.services, html: h.html, painted: true, connected: true)
        views.append(spare)
        spare.frame = pool.parking.bounds
        pool.parking.addSubview(spare)
        pool.slot.parked(spare)
        #expect(pool.spares.count == 1)

        // Open an untouched New Tab page in `h.pane`, then switch back to the first tab so that page is hidden & idle.
        let idle = try Self.makePage(services: h.services, html: h.html, painted: true, connected: true)
        views.append(idle)
        let firstTabID = try #require(h.pane.pane.tabs.first?.id)
        let opened = tabs.openTab(in: h.pane, newTab: (NewTabPage.sparePage(h.services), NewTabPage.handler(h.services, cwd: nil, open: { _, _ in })), spare: idle, select: true)
        #expect(opened)
        _ = h.services.presentation.showNow(h.pane)
        h.pane.select(TabID(firstTabID))
        _ = h.services.presentation.showNow(h.pane)
        #expect(tabs.idlePage() === idle, "setup: hidden untouched New Tab page must be recognized as idle")

        // Cmd+D split from the non-New-Tab active tab: must reuse `idle` and leave `spare` in the 1-slot pool!
        #expect(NewTabPage.split(h.pane, edge: .right))
        #expect(pool.spares.count == 1 && pool.spares.first === spare,
                "Cmd-D burned the 1-slot spare pool instead of reusing the untouched hidden idle page")
        #expect(tabs.idlePage() == nil, "idle page should have been adopted by the split pane")
    }
}
