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

    /// The app with one window showing the pane, on a daemon that advertises `capabilities` and never answers.
    private static func shown(capabilities: [String] = served) async throws -> Shown {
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
        store.apply(snapshot: tree())
        let controller = try #require(services.windows.openWindow(workspaces: [workspace], frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        // test-wait: the window shows the workspace's pane once its content controller builds it.
        for _ in 0..<200 where controller.workspaceContent?.panes.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        let content = try #require(controller.workspaceContent)
        try #require(content.panes.count == 1, "the window never showed the workspace's pane")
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
