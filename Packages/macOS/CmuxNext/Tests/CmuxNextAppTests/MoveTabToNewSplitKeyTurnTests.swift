import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
@testable import CmuxNextTabs
import Foundation
import Testing

// CmuxNextLayout has its own PaneID and ScreenID; the daemon tree takes the daemon's.
private typealias DaemonPaneID = CmuxNextDaemon.PaneID
private typealias DaemonScreenID = CmuxNextDaemon.ScreenID

/// Move Tab to New Split (`tab.moveToNewSplit`) shows its new pane in the turn of its key. Before, the handler took
/// 0.5 ms and the pane showed only at the daemon's `move-tab-to-split` reply: 26 to 35 ms after the key in a
/// 30-workspace session, 164 ms (quiet) to 184 ms (chats streaming) in a 1,500-workspace one, and never in the
/// action's own main-thread pass (`debug.action_stages`: `local_in_pass` false, expect `pane_added`). With
/// `tab-split-client-pane-v1` the store shows the move as an intent (`Intent.splitTab`): the tab is in a stand-in pane
/// under the pane id the request carries, the window's layout takes it in the handler's turn, and the reply confirms it.
///
/// What these read is what `debug.action_stages` reads for `pane_added`: the count of the window content's panes
/// (`WorkspaceContentController.panes`), when the handler returns.
///
/// The app has a connection that never becomes ready, as in `PaneVerbsKeyTurnTests`: no answer comes while a handler's
/// turn is checked, and the command is then refused (`DaemonError.notConnected`), so the refusal is real.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct MoveTabToNewSplitKeyTurnTests {
    private static let pane = DaemonPaneID(rawValue: 1)
    private static let stays = SurfaceID(rawValue: 1), moves = SurfaceID(rawValue: 2)
    private static let screen = DaemonScreenID(rawValue: 1)
    private static let workspace = "move-tab-split-ws"
    /// What the bundled daemon serves for this move: the tab drag commands, the new pane's client id and the split's sizing.
    private static let served = ["tab-drag-v1", "tab-split-client-pane-v1", "split-sizing-policy-v1", "tab-split-keep-focus-v1"]

    /// One pane with two tabs, alone on its screen.
    private static func tree() -> DaemonTree {
        let tabs = [stays, moves].map { TabSnapshot(surface: $0, title: "~") }
        let screen = ScreenSnapshot(id: screen, active: true, activePane: pane, layout: .leaf(pane), panes: [PaneSnapshot(id: pane, tabs: tabs)])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: workspace), name: "move tab", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: workspace), index: 0)])
        return tree
    }

    private struct Shown {
        let services: AppServices
        let controller: WindowController
        let content: WorkspaceContentController
        /// The controller of daemon pane 1, which holds both tabs.
        let source: PaneController

        var store: DaemonStore { services.daemon.store }
        /// The panes the window's content shows: what `debug.action_stages` counts for `pane_added`.
        var paneCount: Int { content.panes.count }
        /// The panes of the shown screen in layout order, as the store's handles.
        var order: [DaemonPaneID] {
            (content.layoutModel.screens.first?.layout.panes ?? []).compactMap { content.handles.panes[$0] }
        }
        /// The stand-in panes in the store's visible records.
        var standIns: [PaneModel] { store.panesByHandle.values.filter { ProvisionalPane.isStandIn($0.handle) } }
        var pendingSplits: Int { store.pendingIntents.count { if case .splitTab = $0 { true } else { false } } }

        func close() {
            controller.teardown()
            controller.window?.close()
            services.daemon.shutdownConnection()
        }
    }

    /// The app with one window showing the pane (or `showing`'s panes), on a daemon that advertises `capabilities` and never answers.
    private static func shown(capabilities: [String] = served, showing: DaemonTree = tree()) async throws -> Shown {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let list = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["# + list + "]}"
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
        let connection = DaemonConnection(endpoint: .init(socketPath: "/tmp/cmux-move-tab-split-\(UUID().uuidString).sock"))
        services.daemon.start(first: { .success((connection, identity)) }, makeConnection: { connection })
        await services.daemon.firstConnection()
        try #require(services.daemon.connection != nil, "the service never took the connection")
        let store = services.daemon.store
        store.connectionState = .connected(identity)
        store.apply(snapshot: showing)
        let count = showing.workspaces.flatMap(\.screens).flatMap(\.panes).count
        let controller = try #require(services.windows.openWindow(workspaces: [workspace], frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        // test-wait: the window shows the workspace's pane once its content controller builds it.
        for _ in 0..<200 where controller.workspaceContent?.panes.count != count { try await Task.sleep(for: .milliseconds(10)) }
        let content = try #require(controller.workspaceContent)
        try #require(content.panes.count == count, "the window never showed the workspace's pane")
        content.contentView.layoutSubtreeIfNeeded()
        let source = try #require(content.panes.values.first { $0.pane.handle == pane })
        PaneHandlers.focus(source.layoutPaneID, in: content)
        try #require(source.pane.tabs.map(\.surface) == [stays, moves], "the pane does not hold its two tabs")
        return Shown(services: services, controller: controller, content: content, source: source)
    }

    /// Runs Move Tab to New Split on the pane's second tab, as a person's.
    private static func move(_ shown: Shown, direction: String = "right") throws -> Bool {
        let tab = try #require(shown.store.tab(surface: moves), "the store has no tab to move")
        let invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: tab.id), arguments: ["direction": .string(direction)], origin: .user)
        return shown.services.registry.perform("tab.moveToNewSplit", invocation: invocation)
    }

    /// Test-harness poll for work on other tasks; the limit is only a failure deadline.
    private static func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        return done()
    }

    /// The gate: when the handler returns, the window shows the new pane and it holds the moved tab.
    @Test(arguments: ["right", "down"])
    func theNewPaneShowsInTheTurnOfItsKey(direction: String) async throws {
        let shown = try await Self.shown()
        defer { shown.close() }
        try #require(shown.paneCount == 1 && shown.standIns.isEmpty)

        // One main-actor turn, no await: the daemon cannot have answered.
        #expect(try Self.move(shown, direction: direction))
        #expect(shown.paneCount == 2, "the window shows no new pane when the handler returns: \(shown.paneCount) pane(s)")
        let standIn = try #require(shown.standIns.first, "the store holds no new pane when the handler returns")
        #expect(standIn.tabs.map(\.surface) == [Self.moves], "the new pane does not hold the moved tab: \(standIn.tabs.map(\.surface))")
        #expect(shown.store.pane(Self.pane)?.tabs.map(\.surface) == [Self.stays], "the moved tab is still in its old pane")
        #expect(shown.order == [Self.pane, standIn.handle], "the layout does not show the new pane after its target: \(shown.order)")
        #expect(shown.pendingSplits == 1, "the move is not a pending intent: \(shown.store.pendingIntents)")
        let layout = try #require(shown.store.screen(containing: Self.pane)?.layout)
        guard case .split(_, _, let axis, _, .leaf(let a), .leaf(let b)) = layout else {
            Issue.record("the store's screen is not split: \(layout)")
            return
        }
        let expected: SplitDirection = direction == "right" ? .right : .down
        #expect(axis == expected)
        #expect(a == Self.pane && b == standIn.handle)
    }

    /// The daemon's answer, as its events and tree bring it: its pane under the minted id, then its layout, which names
    /// the new split by the daemon's own id (the daemon takes the pane's id, not the split's). The window never shows a
    /// third pane, the new pane keeps its controller (nothing is mounted again), and the layout is laid out at most
    /// once more, for the split's new name.
    @Test func theDaemonsPaneAndLayoutTakeTheStandInOverWithNoSecondPane() async throws {
        let shown = try await Self.shown()
        defer { shown.close() }

        // One main-actor turn from the key to the last expectation: the refusal of this harness cannot land in it.
        #expect(try Self.move(shown))
        let standIn = try #require(shown.standIns.first), minted = try #require(standIn.resourceID)
        let controller = try #require(shown.content.panes.values.first { $0.pane === standIn }, "the stand-in pane has no controller")
        let made = DaemonPaneID(rawValue: 9)

        // `pane-added` comes first: the daemon's pane is the stand-in's model, under the daemon's handle.
        _ = shown.store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .paneAdded(PaneDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: Self.screen, pane: made, index: 1,
            entity: PaneSnapshot(id: made, resourceID: minted, tabs: []), clientTransactionID: nil)))])
        shown.content.applyLayoutIfChanged()
        #expect(shown.paneCount == 2, "the window shows \(shown.paneCount) panes after the daemon's pane arrived")
        #expect(shown.standIns.isEmpty, "the stand-in shows beside the daemon's pane")
        #expect(shown.order == [Self.pane, made], "the layout lost the new pane between the daemon's events: \(shown.order)")
        #expect(shown.content.panes.values.contains { $0 === controller }, "the new pane was mounted again when the daemon's pane arrived")
        #expect(controller.pane.handle == made)

        // Then the daemon's tree: the tab in its pane and a split under the daemon's own public id.
        let applies = shown.content.debugApplies
        let split = LayoutNode.split(id: CmuxNextDaemon.SplitID(rawValue: 20), resourceID: ResourceID(rawValue: "split_" + String(repeating: "d", count: 32)),
                                     direction: .right, ratio: 0.5, a: .leaf(Self.pane), b: .leaf(made))
        let panes = [PaneSnapshot(id: Self.pane, tabs: [TabSnapshot(surface: Self.stays, title: "~")]),
                     PaneSnapshot(id: made, resourceID: minted, tabs: [TabSnapshot(surface: Self.moves, title: "~")])]
        var landed = DaemonTree(registryID: "s-local", workspaceRevision: 2, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: Self.workspace), name: "move tab",
                              screens: [ScreenSnapshot(id: Self.screen, active: true, activePane: made, layout: split, panes: panes)]),
        ])
        landed.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: Self.workspace), index: 0)])
        shown.store.apply(snapshot: landed)
        shown.content.applyLayoutIfChanged()
        #expect(shown.store.screen(containing: Self.pane)?.layout == split, "the store does not hold the daemon's one split")
        #expect(shown.paneCount == 2, "the window shows \(shown.paneCount) panes after the daemon's layout")
        #expect(shown.order == [Self.pane, made])
        #expect(shown.content.panes.values.contains { $0 === controller }, "the new pane was mounted again when the daemon's layout arrived")
        #expect(shown.store.pane(made)?.tabs.map(\.surface) == [Self.moves] && shown.store.pane(Self.pane)?.tabs.map(\.surface) == [Self.stays])
        #expect(shown.content.debugApplies - applies <= 1, "the daemon's layout cost \(shown.content.debugApplies - applies) layout applies")
    }

    /// The refusal: the stand-in goes away, the tab is back where it was, and the failure is reported once.
    @Test func aRefusedMoveTakesThePaneOutPutsTheTabBackAndIsReportedOnce() async throws {
        let shown = try await Self.shown()
        defer { shown.close() }
        var refusals: [String] = []
        shown.services.registry.refusalObserver = { reason, _ in refusals.append(reason) }

        var ran = false
        let work = shown.services.registry.capturingWork { ran = (try? Self.move(shown)) ?? false }
        #expect(ran)
        try #require(shown.paneCount == 2 && shown.standIns.count == 1, "the pane does not show before the daemon's answer, so there is nothing to take back")
        var failures: [String] = []
        for task in work { if let failure = await task.value { failures.append(failure.message) } }

        #expect(failures.count == 1, "the refused move is reported once to its caller: \(failures)")
        let back = await Self.eventually { shown.paneCount == 1 }
        #expect(back, "the window still shows the new pane after the daemon refused the move: \(shown.paneCount) pane(s)")
        #expect(shown.standIns.isEmpty, "the store still holds the stand-in pane")
        #expect(shown.store.pane(Self.pane)?.tabs.map(\.surface) == [Self.stays, Self.moves], "the tab is not back where it was")
        #expect(shown.store.screen(containing: Self.pane)?.layout == .leaf(Self.pane), "the store still shows the refused split")
        #expect(shown.order == [Self.pane], "the layout still shows the refused split: \(shown.order)")
        #expect(shown.store.pendingIntents.isEmpty, "the refused move is still pending")
        let moved = try #require(shown.store.tab(surface: Self.moves))
        #expect(!shown.source.stripModel.departures.contains(StripTabID(moved.id)), "the refused move left the tab marked as leaving its strip")
        #expect(refusals.count <= 1, "the person was told more than once: \(refusals)")
    }

    /// A daemon that does not take the new pane's id keeps the old path: nothing shows before its reply, so nothing
    /// can show under an id the daemon's pane will not have.
    @Test func withoutTheCapabilityTheMoveWaitsForTheDaemon() async throws {
        let shown = try await Self.shown(capabilities: ["tab-drag-v1", "split-sizing-policy-v1"])
        defer { shown.close() }
        #expect(try Self.move(shown))
        #expect(shown.paneCount == 1 && shown.standIns.isEmpty, "a stand-in showed for a daemon that cannot take its id")
        #expect(shown.pendingSplits == 0)
        #expect(shown.store.pane(Self.pane)?.tabs.map(\.surface) == [Self.stays, Self.moves])
    }
}

/// A drag's drop on a pane's edge zone is the same move (`TabDragSession.executeTab`, `.newSplit`: `roomDecided`), and it
/// shows in the drop's turn as the key's does. Before, a drop always waited for the daemon's reply: the pane the tab
/// was dragged out of kept its whole room until the reply, and the new pane came only then. A pane's only tab dropped
/// on another pane's edge closes its pane: the pane leaves in the drop's turn too, so no pane shows empty. A drop whose
/// sizes the daemon would then change (the emptied pane's leaving joins two runs of panes) still waits.
extension MoveTabToNewSplitKeyTurnTests {
    /// What a drag's settle heard, in order.
    @MainActor private final class Settles { var values: [Bool] = [] }

    private static let other = DaemonPaneID(rawValue: 2), third = SurfaceID(rawValue: 3)

    /// Two panes side by side: the pane with two tabs, and one more with a tab of its own.
    private static func twoPanes() -> DaemonTree {
        let split = LayoutNode.split(id: CmuxNextDaemon.SplitID(rawValue: 10), resourceID: ResourceID(rawValue: "split_" + String(repeating: "a", count: 32)),
                                     direction: .right, ratio: 0.5, a: .leaf(pane), b: .leaf(other))
        let panes = [PaneSnapshot(id: pane, tabs: [stays, moves].map { TabSnapshot(surface: $0, title: "~") }),
                     PaneSnapshot(id: other, tabs: [TabSnapshot(surface: third, title: "~")])]
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: workspace), name: "move tab",
                              screens: [ScreenSnapshot(id: screen, active: true, activePane: pane, layout: split, panes: panes)]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: workspace), index: 0)])
        return tree
    }

    /// The drop of tab `surface` on `edge` of pane `target`, as a tab drag's commit makes it.
    private static func drop(_ shown: Shown, _ surface: SurfaceID = moves, on target: DaemonPaneID = pane, edge: PaneEdge,
                             settle: @escaping @MainActor (Bool) -> Void = { _ in }) throws {
        let tab = try #require(shown.store.tab(surface: surface), "the store has no tab to drop")
        let onto = try #require(shown.store.pane(target), "the store has no pane to drop on")
        TabMoves.toNewSplit(tab, pane: onto, edge: edge, services: shown.services, roomDecided: true, completion: settle)
    }

    /// Each edge zone of the tab's own pane: when the drop's turn ends the window shows the new pane on that edge,
    /// and it holds the dropped tab.
    @Test(arguments: [PaneEdge.left, .right, .top, .bottom])
    func aDropOnAnEdgeOfItsOwnPaneShowsTheNewPaneInTheDropsTurn(edge: PaneEdge) async throws {
        let shown = try await Self.shown()
        defer { shown.close() }
        try #require(shown.paneCount == 1 && shown.standIns.isEmpty)

        // One main-actor turn, no await: the daemon cannot have answered.
        try Self.drop(shown, edge: edge)
        #expect(shown.paneCount == 2, "the window shows no new pane when the drop's turn ends: \(shown.paneCount) pane(s)")
        let standIn = try #require(shown.standIns.first, "the store holds no new pane when the drop's turn ends")
        #expect(standIn.tabs.map(\.surface) == [Self.moves], "the new pane does not hold the dropped tab: \(standIn.tabs.map(\.surface))")
        #expect(shown.store.pane(Self.pane)?.tabs.map(\.surface) == [Self.stays], "the dropped tab is still in its old pane")
        let first = edge == .left || edge == .top
        #expect(shown.order == (first ? [standIn.handle, Self.pane] : [Self.pane, standIn.handle]), "the new pane is not on the \(edge.rawValue) edge: \(shown.order)")
        #expect(shown.pendingSplits == 1, "the drop is not a pending intent: \(shown.store.pendingIntents)")
    }

    /// A tab dropped on the edge of another pane: the new pane shows beside that pane in the drop's turn, and the
    /// tab's own pane keeps its other tab.
    @Test(arguments: [PaneEdge.left, .right, .top, .bottom])
    func aDropOnAnEdgeOfAnotherPaneShowsTheNewPaneInTheDropsTurn(edge: PaneEdge) async throws {
        let shown = try await Self.shown(showing: Self.twoPanes())
        defer { shown.close() }
        try #require(shown.paneCount == 2 && shown.standIns.isEmpty)

        try Self.drop(shown, on: Self.other, edge: edge)
        #expect(shown.paneCount == 3, "the window shows no new pane when the drop's turn ends: \(shown.paneCount) pane(s)")
        let standIn = try #require(shown.standIns.first, "the store holds no new pane when the drop's turn ends")
        #expect(standIn.tabs.map(\.surface) == [Self.moves])
        #expect(shown.store.pane(Self.pane)?.tabs.map(\.surface) == [Self.stays] && shown.store.pane(Self.other)?.tabs.map(\.surface) == [Self.third])
        let first = edge == .left || edge == .top
        #expect(shown.order == (first ? [Self.pane, standIn.handle, Self.other] : [Self.pane, Self.other, standIn.handle]),
                "the new pane is not on the \(edge.rawValue) edge of the pane it was dropped on: \(shown.order)")
    }

    /// A refused drop: the new pane goes, the tab is back in its pane at its place, and the drag hears one refusal,
    /// which is what restores its source strip (`TabDragLifecycle.settle`).
    @Test func aRefusedDropTakesThePaneOutAndPutsTheTabBack() async throws {
        let shown = try await Self.shown(showing: Self.twoPanes())
        defer { shown.close() }
        let heard = Settles()
        var dropped = false
        let work = shown.services.registry.capturingWork {
            dropped = (try? Self.drop(shown, on: Self.other, edge: .bottom) { heard.values.append($0) }) != nil
        }
        #expect(dropped)
        try #require(shown.paneCount == 3 && shown.standIns.count == 1, "the pane does not show before the daemon's answer, so there is nothing to take back")
        for task in work { _ = await task.value }

        #expect(heard.values == [false], "the drag did not hear one refusal: \(heard.values)")
        let back = await Self.eventually { shown.paneCount == 2 }
        #expect(back, "the window still shows the new pane after the daemon refused the drop: \(shown.paneCount) pane(s)")
        #expect(shown.standIns.isEmpty, "the store still holds the stand-in pane")
        #expect(shown.store.pane(Self.pane)?.tabs.map(\.surface) == [Self.stays, Self.moves], "the tab is not back where it was")
        #expect(shown.order == [Self.pane, Self.other], "the layout still shows the refused split: \(shown.order)")
        #expect(shown.store.pendingIntents.isEmpty, "the refused drop is still pending")
        let moved = try #require(shown.store.tab(surface: Self.moves))
        #expect(!shown.source.stripModel.departures.contains(StripTabID(moved.id)), "the refused drop left the tab marked as leaving its strip")
    }

    /// The controller of the pane with handle `handle`.
    private static func controller(_ handle: DaemonPaneID, in shown: Shown) throws -> PaneController {
        try #require(shown.content.panes.values.first { $0.pane.handle == handle }, "the window has no pane \(handle)")
    }

    /// A pane's only tab dropped on an edge of another pane closes its pane. When the drop's turn ends the window shows
    /// the new pane on that edge, holding the tab, and no longer shows the pane the tab left: no pane shows empty.
    /// Before, nothing showed until the daemon's reply: the tab's pane came back whole at the drop and left at the reply.
    @Test(arguments: [PaneEdge.left, .right, .top, .bottom])
    func aDropOfAPanesOnlyTabShowsTheNewPaneAndTakesItsPaneOutInTheDropsTurn(edge: PaneEdge) async throws {
        let shown = try await Self.shown(showing: Self.twoPanes())
        defer { shown.close() }
        shown.content.layoutModel.splitSizingOverride = .even
        try #require(shown.order == [Self.pane, Self.other] && shown.standIns.isEmpty)
        let emptied = try Self.controller(Self.other, in: shown)

        // One main-actor turn, no await: the daemon cannot have answered.
        try Self.drop(shown, Self.third, on: Self.pane, edge: edge)
        let standIn = try #require(shown.standIns.first, "the store holds no new pane when the drop's turn ends")
        #expect(standIn.tabs.map(\.surface) == [Self.third], "the new pane does not hold the dropped tab: \(standIn.tabs.map(\.surface))")
        #expect(shown.store.pane(Self.other)?.tabs.isEmpty == true, "the dropped tab is still in its old pane")
        let first = edge == .left || edge == .top
        #expect(shown.order == (first ? [standIn.handle, Self.pane] : [Self.pane, standIn.handle]),
                "the window does not show the new pane on the \(edge.rawValue) edge with the emptied pane out: \(shown.order)")
        #expect(shown.content.layoutModel.isClosing(emptied.layoutPaneID), "the emptied pane is not held out of the layout")
        #expect(shown.order.allSatisfy { shown.store.pane($0)?.tabs.isEmpty == false }, "a pane shows with no tab: \(shown.order)")
        #expect(shown.pendingSplits == 1, "the drop is not a pending intent: \(shown.store.pendingIntents)")
    }

    /// A refused drop of a pane's only tab: the new pane goes, the tab's pane shows again holding its tab at its place,
    /// and the drag hears one refusal.
    @Test func aRefusedDropOfAPanesOnlyTabShowsItsPaneAgainWithItsTab() async throws {
        let shown = try await Self.shown(showing: Self.twoPanes())
        defer { shown.close() }
        shown.content.layoutModel.splitSizingOverride = .even
        let emptied = try Self.controller(Self.other, in: shown)
        let heard = Settles()
        var dropped = false
        let work = shown.services.registry.capturingWork {
            dropped = (try? Self.drop(shown, Self.third, on: Self.pane, edge: .bottom) { heard.values.append($0) }) != nil
        }
        #expect(dropped)
        try #require(shown.standIns.count == 1 && !shown.order.contains(Self.other),
                     "the drop does not show before the daemon's answer, so there is nothing to take back: \(shown.order)")
        for task in work { _ = await task.value }

        #expect(heard.values == [false], "the drag did not hear one refusal: \(heard.values)")
        let back = await Self.eventually { shown.order == [Self.pane, Self.other] }
        #expect(back, "the window does not show the tab's pane again after the daemon refused the drop: \(shown.order)")
        #expect(shown.standIns.isEmpty, "the store still holds the stand-in pane")
        #expect(shown.store.pane(Self.other)?.tabs.map(\.surface) == [Self.third], "the tab is not back in its pane")
        #expect(!shown.content.layoutModel.isClosing(emptied.layoutPaneID), "the refused drop left the tab's pane held out of the layout")
        #expect(shown.store.pendingIntents.isEmpty, "the refused drop is still pending")
        let moved = try #require(shown.store.tab(surface: Self.third))
        #expect(!emptied.stripModel.departures.contains(StripTabID(moved.id)), "the refused drop left the tab marked as leaving its strip")
    }

    /// A pane beside a column of two, the upper pane's only tab dropped beside the lower one: the lower pane's new
    /// split joins the row it was in, and the daemon then shares that row out among three, which is not what the
    /// window would show (a half and two quarters). That drop waits for the daemon, so no size jumps at its reply.
    @Test func aDropOfAPanesOnlyTabThatJoinsTwoRunsStillWaitsForTheDaemon() async throws {
        let far = DaemonPaneID(rawValue: 3)
        func split(_ id: UInt64, _ direction: SplitDirection, _ a: LayoutNode, _ b: LayoutNode) -> LayoutNode {
            .split(id: CmuxNextDaemon.SplitID(rawValue: id), resourceID: ResourceID(rawValue: "split_" + String(repeating: "\(id % 10)", count: 32)),
                   direction: direction, ratio: 0.5, a: a, b: b)
        }
        let panes = [PaneSnapshot(id: far, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 4), title: "~")]),
                     PaneSnapshot(id: Self.other, tabs: [TabSnapshot(surface: Self.third, title: "~")]),
                     PaneSnapshot(id: Self.pane, tabs: [Self.stays, Self.moves].map { TabSnapshot(surface: $0, title: "~") })]
        let layout = split(10, .right, .leaf(far), split(11, .down, .leaf(Self.other), .leaf(Self.pane)))
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: Self.workspace), name: "move tab",
                              screens: [ScreenSnapshot(id: Self.screen, active: true, activePane: Self.pane, layout: layout, panes: panes)]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: Self.workspace), index: 0)])
        let shown = try await Self.shown(showing: tree)
        defer { shown.close() }
        shown.content.layoutModel.splitSizingOverride = .even
        let emptied = try Self.controller(Self.other, in: shown)

        try Self.drop(shown, Self.third, on: Self.pane, edge: .right)
        #expect(shown.standIns.isEmpty && shown.pendingSplits == 0, "a stand-in showed for a drop the daemon sizes differently")
        #expect(shown.store.pane(Self.other)?.tabs.map(\.surface) == [Self.third])
        #expect(!shown.content.layoutModel.isClosing(emptied.layoutPaneID), "the tab's pane left for a drop that waits")
        #expect(shown.order == [far, Self.other, Self.pane], "the layout changed before the daemon's answer: \(shown.order)")
    }

    /// A pane's only tab moved beside another pane by anything but a drag's drop (a link opened beside, an agent's
    /// tab placed beside its parent) still waits for the daemon: only the drop hides the emptied pane in its turn.
    @Test func aMoveOfAPanesOnlyTabThatIsNoDropStillWaitsForTheDaemon() async throws {
        let shown = try await Self.shown(showing: Self.twoPanes())
        defer { shown.close() }
        let tab = try #require(shown.store.tab(surface: Self.third)), onto = try #require(shown.store.pane(Self.pane))
        TabMoves.toNewSplit(tab, pane: onto, edge: .bottom, services: shown.services, keepFocus: true)
        #expect(shown.standIns.isEmpty && shown.pendingSplits == 0, "a stand-in showed for a move that closes a pane and is no drop")
        #expect(shown.store.pane(Self.other)?.tabs.map(\.surface) == [Self.third])
        #expect(shown.order == [Self.pane, Self.other])
    }
}
