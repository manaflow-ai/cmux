import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// What a Close Tab of an untouched New Tab page costs its page in the key's own turn, in the app, by count
/// (`debug.new_tab state` gives the same numbers under `parked`: `page_layouts`, `returns_noted`,
/// `returns_moved_now`, `returns_settled`).
///
/// Before: the pane's strip update moved the closed page into the pool's parking view, and the tab's release gave it
/// the spare's context and its place in the pool's queue, both in the close's turn: a move and two layouts of a page
/// nobody sees, 20 to 30 ms at the end of the key's turn in a large session (the turn ended at 47 to 57 ms, against
/// 26 ms before closed pages came back).
///
/// The count: `closes` pairs of Close Tab and New Tab with no rest between them (the test never gives up its turn,
/// so no timer of the pool runs). For each close: is the page still where its pane left it, hidden; did the parking
/// view get a page or lay one out; is the page in the pool's queue. For each New Tab key after it: does it get the
/// page that waits, in the window. The answers must be the same for every number of pairs before.
///
/// The rig is `NewTabSpareStaysInWindowTests`' (a window that is never ordered in, inert painted pages).
@MainActor @Suite(.serialized)
struct NewTabCloseTurnMovesNoPageTests {
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "close-turn-ws"), name: "close", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "close-turn-ws"), index: 0)])
        return tree
    }

    /// What the turns of one pair did.
    private struct Pair {
        /// The close's turn moved the page out of its pane, or put a page in the parking view.
        var moved: Bool
        /// The close's turn laid out or sized a page in the parking view.
        var laidOut: Bool
        /// The close's turn put the page in the pool's queue, or the pool does not hold it for its turn at rest.
        var queued: Bool
        /// The New Tab key after the close got the page that was closed.
        var samePage: Bool
        /// That page was in the window, in the pool's parking view, when the key got it.
        var inParking: Bool
    }

    @Test(.timeLimit(.minutes(2)), arguments: [1, 3, 12])
    func aCloseTabKeysTurnMovesNoPageAndLaysNoneOut(closes: Int) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["close-turn-ws"], frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        let folder = FileManager.default.temporaryDirectory.appending(path: "close-turn-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pool = services.newTabSpares
        var pages: [AgentPaneView] = []
        defer {
            pool.makeSpare = nil
            pool.dropAll()
            pages.forEach { $0.close() }
            controller.teardown()
            controller.window?.close()
            try? FileManager.default.removeItem(at: folder)
        }
        for _ in 0..<200 where controller.workspaceContent?.panes.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        let content = try #require(controller.workspaceContent)
        content.contentView.layoutSubtreeIfNeeded()
        let window = try #require(controller.window)
        let pane = try #require(content.panes.values.first)

        // An inert page stands in for WebKit's (as `NewTabRapidPairTests.filledPool`): loaded and painted.
        let html = folder.appending(path: "index.html")
        try Data("<html><body>New Tab close fixture</body></html>".utf8).write(to: html)
        let made: (AgentPaneNewTab) -> AgentPaneView? = { page in
            let model = AgentPaneModel(host: services.agentTabs.host, newTab: page)
            guard let view = AgentPaneView(model: model, source: .bundled(html)) else { return nil }
            model.hasHandshake = true
            model.markPainted()
            view.redraw.nextFrameOverride = { body in body() }
            return view
        }
        pool.dropAll()
        pool.capacity = 2
        pool.makeSpare = made // a timer of the pool that runs after the test makes no real page
        pool.retarget(window)
        try #require(pool.target === window, "fixture: the pool has no target window")
        try #require(pool.spares.isEmpty, "fixture: the pool holds \(pool.spares.count) spares before the run")

        // The pane shows an untouched New Tab page, as after a Cmd-T. From here on the test keeps its turn.
        let first = try #require(made(NewTabPage.sparePage(services)), "fixture: no page")
        pages.append(first)
        pane.view.install(first)
        try #require(first.window === window, "fixture: the page is not in the window")
        var shown = first
        var pairs: [Pair] = []
        for pair in 1...closes {
            let parked = pool.parking.counts, held = pool.parking.subviews.count, queued = pool.spares.count
            // Cmd-W: the strip update retires the page and drops it as closed; then the tab's release offers it to the
            // pool as the app does (`NewTabSparePool.start`: at rest). Then the layout pass that ends the key's turn.
            pane.view.retire(shown)
            pane.view.dropClosedParked { [] }
            try #require(pool.recycle(shown, atRest: true), "fixture: pair \(pair): the pool refused the closed page (\(pool.lastRecycleRefusal ?? "no reason"))")
            content.contentView.layoutSubtreeIfNeeded()
            let moved = shown.superview !== pane.view.contentHost || !shown.isHidden || pool.parking.subviews.count != held
            let laidOut = pool.parking.counts != parked
            let waits = pool.spares.count == queued && pool.role(of: shown) == .returning && pool.parked.work.waits(for: "return")

            // Cmd-T at once: no page is ready, so the key takes the page that waits, and the pane shows it.
            let taken = try #require(pool.take(for: window, size: NewTabSparePool.newTabContentSize(in: pane))?.view, "pair \(pair): the New Tab key found no page")
            pairs.append(Pair(moved: moved, laidOut: laidOut, queued: !waits, samePage: taken === shown,
                              inParking: taken.window === window && taken.superview === pool.parking))
            pane.view.install(taken)
            try #require(taken.superview === pane.view.contentHost && !taken.isHidden, "fixture: pair \(pair): the pane does not show the page")
            if !pages.contains(where: { $0 === taken }) { pages.append(taken) }
            shown = taken
        }
        try #require(pairs.count == closes, "fixture: \(pairs.count) pairs, not \(closes)")
        let counts = pool.parked.returns.counts
        print("close turn, \(closes) pairs: moved \(pairs.filter(\.moved).count), laid out \(pairs.filter(\.laidOut).count), queued \(pairs.filter(\.queued).count); returns \(counts)")
        let moved = pairs.filter(\.moved).count
        #expect(moved == 0, "\(moved) of \(closes) closes moved the closed page, or put a page in the parking view, in the close's own turn")
        let laidOut = pairs.filter(\.laidOut).count
        #expect(laidOut == 0, "\(laidOut) of \(closes) closes laid out a page out of sight in the close's own turn")
        let queued = pairs.filter(\.queued).count
        #expect(queued == 0, "\(queued) of \(closes) closed pages were in the pool's queue, or not held for a turn at rest, right after the close")
        #expect(counts.noted == closes && counts.released == closes && counts.movedNow == 0, "\(counts)")
        let other = pairs.filter { !$0.samePage }.count
        #expect(other == 0, "\(other) of \(closes) New Tab keys did not get the page that was closed")
        let outside = pairs.filter { !$0.inParking }.count
        #expect(outside == 0, "\(outside) of \(closes) New Tab keys took a page that was not in the parking view of the window")
        #expect(counts.settled == closes && counts.left == 0, "\(counts)")
    }

    /// Close Tab on a pane's only tab (a closed split), in the app's order: the tab's release comes while the pane
    /// still shows the page (there is no tab to switch to first), and the pane then lets its content go as for any
    /// released tab (`PaneController.letGo`: `detachContent()`, which asks nobody). The page must still be in the
    /// window after that, held by the pool, and the next New Tab key must get it.
    ///
    /// When the release only marked a page its pane still showed, the pane's `detachContent()` took it out of the
    /// window: it was closed and the pool made another (on a running copy: `returns_released` +1,
    /// `returns_moved_now` +0, one page fewer), where it had been kept before closed pages waited for a turn at rest.
    @Test(.timeLimit(.minutes(2)))
    func aPageItsPaneStillShowsAtItsReleaseStaysInTheWindow() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["close-turn-ws"], frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        let folder = FileManager.default.temporaryDirectory.appending(path: "close-shown-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pool = services.newTabSpares
        var pages: [AgentPaneView] = []
        defer {
            pool.makeSpare = nil
            pool.dropAll()
            pages.forEach { $0.close() }
            controller.teardown()
            controller.window?.close()
            try? FileManager.default.removeItem(at: folder)
        }
        for _ in 0..<200 where controller.workspaceContent?.panes.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        let content = try #require(controller.workspaceContent)
        content.contentView.layoutSubtreeIfNeeded()
        let window = try #require(controller.window)
        let pane = try #require(content.panes.values.first)

        let html = folder.appending(path: "index.html")
        try Data("<html><body>New Tab close fixture</body></html>".utf8).write(to: html)
        let made: (AgentPaneNewTab) -> AgentPaneView? = { page in
            let model = AgentPaneModel(host: services.agentTabs.host, newTab: page)
            guard let view = AgentPaneView(model: model, source: .bundled(html)) else { return nil }
            model.hasHandshake = true
            model.markPainted()
            view.redraw.nextFrameOverride = { body in body() }
            return view
        }
        pool.dropAll()
        pool.capacity = 2
        pool.makeSpare = made // a timer of the pool that runs after the test makes no real page
        pool.retarget(window)
        try #require(pool.target === window, "fixture: the pool has no target window")
        try #require(pool.spares.isEmpty, "fixture: the pool holds \(pool.spares.count) spares before the run")

        // The pane shows an untouched New Tab page, its only tab. From here on the test keeps its turn.
        let page = try #require(made(NewTabPage.sparePage(services)), "fixture: no page")
        pages.append(page)
        pane.view.install(page)
        try #require(page.window === window && page.superview === pane.view.contentHost && !page.isHidden, "fixture: the pane does not show the page")
        let queued = pool.spares.count

        // Cmd-W: the release first (the pane still shows the page), then the pane lets its content go.
        try #require(pool.recycle(page, atRest: true), "fixture: the pool refused the closed page (\(pool.lastRecycleRefusal ?? "no reason"))")
        pane.view.detachContent()
        content.contentView.layoutSubtreeIfNeeded()
        #expect(page.window === window, "the closed page left the window when its pane let it go")
        #expect(page.superview === pool.parking, "the closed page is not in the pool's parking view")
        #expect(!page.model.pageClosed, "the closed page was closed")
        #expect(pool.role(of: page) == .returning && pool.spares.count == queued, "the pool does not hold the page for its turn, or put it in its queue in the close's turn")
        let counts = pool.parked.returns.counts
        #expect(counts.released == 1 && counts.movedNow == 1 && counts.noted == 0, "\(counts)")

        // The next New Tab key: no page is ready, so it takes the page that waits.
        let taken = try #require(pool.take(for: window, size: NewTabSparePool.newTabContentSize(in: pane))?.view, "the New Tab key found no page")
        if !pages.contains(where: { $0 === taken }) { pages.append(taken) }
        #expect(taken === page, "the New Tab key did not get the page that was closed")
        let after = pool.parked.returns.counts
        #expect(after.settled == 1 && after.movedAtSettle == 0 && after.left == 0, "\(after)")
    }

    /// The closed pages that wait for their turn at rest hold their room in the pool: with the pool's own page and two
    /// that wait, a third close is refused, as it is when the two are in the queue. Then each one comes back in a turn
    /// of its own (the test runs the turns: `settleReturned`).
    ///
    /// The rig is `NewTabSparePressureTests`' (a pool of a window's own, inert painted pages standing in for WebKit's).
    @Test(.timeLimit(.minutes(2)))
    func closedPagesThatWaitForTheirTurnHoldTheirRoom() async throws {
        try await NewTabSparePressureTests.withParkedSpare { rig in
            let pool = rig.pool
            var shown: [AgentPaneView] = []
            for press in 1...3 {
                shown.append(try #require(rig.cmdT(), "fixture: no spare for Cmd-T \(press)"))
                await NewTabSparePressureTests.until { pool.spare != nil }
            }
            try #require(pool.spares.count == 1, "fixture: the pool did not make its next page")
            #expect(pool.recycle(shown[0], atRest: true) && pool.recycle(shown[1], atRest: true), "\(pool.lastRecycleRefusal ?? "no reason")")
            #expect(pool.spares.count == 1, "a release's own turn put a closed page in the pool's queue")
            #expect(!pool.recycle(shown[2], atRest: true), "the pool took back a third closed page over its own and the two that wait")
            #expect(pool.lastRecycleRefusal == "slot full")

            pool.parked.settleReturned()
            #expect(pool.spares.count == 2 && pool.spares.contains { $0 === shown[0] }, "the first turn did not bring the oldest closed page back")
            pool.parked.settleReturned()
            #expect(pool.spares.count == 3 && pool.spares.contains { $0 === shown[1] })
            #expect(pool.parked.returns.pending() == 0)
        }
    }
}
