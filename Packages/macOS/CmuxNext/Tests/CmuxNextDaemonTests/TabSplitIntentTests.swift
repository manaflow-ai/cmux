import Foundation
import Testing
@testable import CmuxNextDaemon

/// A tab dropped on a pane's edge (`move-tab-to-split {pane_id}`, `tab-split-client-pane-v1`) shows in a new pane
/// beside the target in the drop's own turn, and a source pane it was the only tab of leaves in that turn too.
/// Before, the drop showed nothing until the daemon's reply and the snapshot its echo asks for.
@MainActor
struct TabSplitIntentTests {
    private static let key = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000021")
    private static let workspace = WorkspaceHandle(rawValue: 1)
    private static let screen = ScreenID(rawValue: 2)
    /// The pane the daemon makes for the move.
    private static let made = PaneID(rawValue: 20)

    private static func split(_ direction: SplitDirection, _ ratio: Double, _ a: LayoutNode, _ b: LayoutNode) -> LayoutNode {
        .split(id: nil, resourceID: nil, direction: direction, ratio: ratio, a: a, b: b)
    }

    /// Pane 10 (tabs 1 and 7) left of pane 11 (tab 3) over pane 12 (tab 9).
    private static let layout = split(.right, 0.5, .leaf(10), split(.down, 0.5, .leaf(11), .leaf(12)))
    private static let panes = [
        PaneSnapshot(id: 10, tabs: [TabSnapshot(surface: 1), TabSnapshot(surface: 7)]),
        PaneSnapshot(id: 11, tabs: [TabSnapshot(surface: 3)]),
        PaneSnapshot(id: 12, tabs: [TabSnapshot(surface: 9)]),
    ]

    private static func tree(revision: UInt64 = 1, zoomed: PaneID? = nil, layout: LayoutNode = TabSplitIntentTests.layout,
                             panes: [PaneSnapshot] = TabSplitIntentTests.panes, more: [ScreenSnapshot] = []) -> DaemonTree {
        let first = ScreenSnapshot(id: screen, active: true, activePane: 10, zoomedPane: zoomed, layout: layout, panes: panes)
        return DaemonTree(workspaceRevision: revision, workspaces: [
            WorkspaceSnapshot(id: workspace, key: key, name: "1", screens: [first] + more),
        ])
    }

    /// The daemon's records after tab 9 moved to pane 10's left edge: pane 12 closed, its split gone.
    private static func moved(_ provisional: ProvisionalPane, revision: UInt64) -> DaemonTree {
        tree(revision: revision, layout: split(.right, 0.5, split(.right, 0.5, .leaf(made), .leaf(10)), .leaf(11)), panes: [
            PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID), tabs: [TabSnapshot(surface: 9)]),
            Self.panes[0], Self.panes[1],
        ])
    }

    private static func store(_ tree: DaemonTree = tree()) -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: tree)
        return store
    }

    private static func shownScreen(_ store: DaemonStore) throws -> ScreenModel {
        try #require(store.workspace(id: key.rawValue)?.screens.first)
    }

    /// A tree's shape without its split ids: `R` side by side, `D` stacked, each with its ratio; `new` names one pane.
    private static func shape(_ node: LayoutNode, new: PaneID? = nil) -> String {
        switch node {
        case .leaf(let pane): pane == new ? "new" : "\(pane.rawValue)"
        case .split(_, _, let direction, let ratio, let a, let b):
            "\(direction == .right ? "R" : "D")\(String(format: "%.3f", ratio))(\(shape(a, new: new)),\(shape(b, new: new)))"
        case .stack: "stack"
        case .unknown: "unknown"
        }
    }

    /// How many panes list `surface` (1 = shown once, nowhere twice and never gone).
    private static func listed(_ surface: SurfaceID, in store: DaemonStore) -> Int {
        store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).filter { $0.surface == surface }.count
    }

    private static func intent(_ surface: SurfaceID, beside pane: PaneID, _ edge: PaneEdge, sizing: SplitSizingPolicy? = .halve,
                               in store: DaemonStore) throws -> (intent: Intent, provisional: ProvisionalPane) {
        let shown = try #require(TabSplitMove(surface: surface, pane: pane, edge: edge, sizing: sizing).shown(in: store))
        let provisional = try #require(shown.intent.provisionalPane)
        #expect(shown.paneID == provisional.paneID)
        return (shown.intent, provisional)
    }

    @Test func theDropShowsTheTabInANewPaneBesideTheTargetInTheSameTurn() throws {
        let store = Self.store()
        let (intent, provisional) = try Self.intent(7, beside: 11, .right, in: store)
        store.intend(intent, transaction: .generate())

        let screen = try Self.shownScreen(store)
        #expect(Self.shape(screen.layout, new: provisional.handle) == "R0.500(10,D0.500(R0.500(11,new),12))")
        #expect(screen.panes.map(\.handle) == [10, 11, provisional.handle, 12])
        #expect(store.pane(containing: 7)?.handle == provisional.handle)
        #expect(Self.listed(7, in: store) == 1)
        #expect(store.pane(provisional.handle)?.tabs.map(\.surface) == [7], "the new pane shows a tab of its own")
        #expect(store.pane(10)?.tabs.map(\.surface) == [1])
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func aPaneThatLosesItsOnlyTabLeavesInThatTurn() throws {
        let store = Self.store()
        let (intent, provisional) = try Self.intent(9, beside: 10, .left, in: store)
        store.intend(intent, transaction: .generate())

        let screen = try Self.shownScreen(store)
        #expect(Self.shape(screen.layout, new: provisional.handle) == "R0.500(R0.500(new,10),11)")
        #expect(screen.panes.map(\.handle) == [provisional.handle, 10, 11])
        #expect(store.pane(12) == nil, "the emptied pane is still shown")
        #expect(store.pane(containing: 9)?.handle == provisional.handle)
        #expect(Self.listed(9, in: store) == 1)
        #expect(store.mirrorViolations.isEmpty)
    }

    /// `sizing: even`: the new pane's chain is equal, as the daemon makes it in the same commit.
    @Test func evenSizingSharesTheNewPanesChain() throws {
        let store = Self.store()
        let (intent, provisional) = try Self.intent(9, beside: 10, .left, sizing: .even, in: store)
        store.intend(intent, transaction: .generate())
        #expect(Self.shape(try Self.shownScreen(store).layout, new: provisional.handle) == "R0.667(R0.500(new,10),11)")
    }

    /// `sizing: even`: the panes beside the closed one share its room on its axis (the daemon's close sizing).
    @Test func evenSizingSharesTheRoomTheEmptiedPaneLeft() throws {
        let uneven = Self.split(.right, 0.3, .leaf(10), Self.split(.right, 0.6, .leaf(11), .leaf(12)))
        let store = Self.store(Self.tree(layout: uneven))
        let (intent, provisional) = try Self.intent(9, beside: 10, .bottom, sizing: .even, in: store)
        let transaction = ClientTransactionID.generate()
        store.intend(intent, transaction: transaction)
        #expect(Self.shape(try Self.shownScreen(store).layout, new: provisional.handle) == "R0.500(D0.500(10,new),11)")
        store.rejectIntent(transaction)
        #expect(try Self.shownScreen(store).layout == uneven)
    }

    /// One step of the daemon catching up: the tab shows once, in the one new pane beside pane 10, and pane 12 is gone.
    private static func expectMoved(_ store: DaemonStore, _ provisional: ProvisionalPane, _ step: Comment) throws {
        let screen = try shownScreen(store)
        let holder = try #require(store.pane(containing: 9), step)
        #expect(holder.resourceID == ResourceID(rawValue: provisional.paneID), step)
        #expect(holder.tabs.map(\.surface) == [9], step)
        #expect(listed(9, in: store) == 1, step)
        #expect(screen.panes.map(\.handle) == [holder.handle, 10, 11], step)
        #expect(shape(screen.layout, new: holder.handle) == "R0.500(R0.500(new,10),11)", step)
        #expect(store.pane(10)?.tabs.map(\.surface) == [1, 7], step)
    }

    private static func echo(_ transaction: ClientTransactionID) -> DaemonEvent {
        .tabChanged(TabDelta(workspace: workspace, screen: screen, pane: made, surface: 9, index: 0,
                             entity: TabSnapshot(surface: 9), clientTransactionID: transaction))
    }

    /// The daemon's order when its snapshot was taken before the move: that snapshot, the echo (which names a pane
    /// the store has not heard of, so it asks for a snapshot), then the snapshot that holds the move.
    @Test func theTabStaysInItsNewPaneWhileTheDaemonCatchesUp() throws {
        let store = Self.store()
        let (intent, provisional) = try Self.intent(9, beside: 10, .left, in: store)
        let transaction = ClientTransactionID.generate()
        store.intend(intent, transaction: transaction)
        try Self.expectMoved(store, provisional, "after the drop")

        store.apply(snapshot: Self.tree(revision: 2))
        try Self.expectMoved(store, provisional, "after a snapshot from before the move")
        #expect(store.pendingIntents.count == 1)

        _ = store.apply(Self.echo(transaction))
        try Self.expectMoved(store, provisional, "after the echo")
        #expect(store.pendingIntents.count == 1, "the move left before the records placed its pane")

        store.apply(snapshot: Self.moved(provisional, revision: 3))
        try Self.expectMoved(store, provisional, "after the snapshot with the move")
        #expect(store.pendingIntents.isEmpty)
        #expect(store.pane(containing: 9)?.handle == Self.made)
        #expect(store.pane(provisional.handle) == nil, "the provisional pane outlived the daemon's")

        store.apply(snapshot: Self.moved(provisional, revision: 4))
        try Self.expectMoved(store, provisional, "after a second snapshot")
        #expect(store.pane(provisional.handle) == nil)
        #expect(try Self.shownScreen(store).panes.count == 3)
    }

    /// The snapshot that holds the move comes before the echo: the daemon's pane shows, never beside a provisional one.
    @Test func aSnapshotWithTheMoveBeforeTheEchoShowsOnePane() throws {
        let store = Self.store()
        let (intent, provisional) = try Self.intent(9, beside: 10, .left, in: store)
        let transaction = ClientTransactionID.generate()
        store.intend(intent, transaction: transaction)

        store.apply(snapshot: Self.moved(provisional, revision: 2))
        try Self.expectMoved(store, provisional, "after the snapshot with the move")
        #expect(store.pane(containing: 9)?.handle == Self.made)
        #expect(store.pane(provisional.handle) == nil)

        _ = store.apply(Self.echo(transaction))
        try Self.expectMoved(store, provisional, "after the echo")
        #expect(store.pendingIntents.isEmpty)
    }

    /// The reply comes before any event of the move: the tab stays shown until the records place its pane.
    @Test func theReplyBeforeTheRecordsKeepsTheTabShown() throws {
        let store = Self.store()
        let (intent, provisional) = try Self.intent(9, beside: 10, .left, in: store)
        let transaction = ClientTransactionID.generate()
        store.intend(intent, transaction: transaction)

        store.noteSettled(transaction, at: 0)
        try Self.expectMoved(store, provisional, "after the reply")
        #expect(store.pendingIntents.count == 1)

        store.apply(snapshot: Self.moved(provisional, revision: 2))
        try Self.expectMoved(store, provisional, "after the snapshot with the move")
        #expect(store.pendingIntents.isEmpty)
        #expect(store.pane(provisional.handle) == nil)
    }

    @Test(arguments: [SplitSizingPolicy.halve, .even])
    func aRefusedMoveRestoresTabsPanesAndLayoutExactly(sizing: SplitSizingPolicy) throws {
        let store = Self.store()
        let before = try Self.shownScreen(store)
        let panes = before.panes, layout = before.layout, columns = before.columns
        let (intent, provisional) = try Self.intent(9, beside: 10, .left, sizing: sizing, in: store)
        let transaction = ClientTransactionID.generate()
        store.intend(intent, transaction: transaction)
        #expect(store.pane(12) == nil)
        store.rejectIntent(transaction)

        let screen = try Self.shownScreen(store)
        #expect(screen.layout == layout)
        #expect(screen.columns == columns)
        #expect(screen.panes.count == panes.count && zip(screen.panes, panes).allSatisfy { $0 === $1 }, "the panes are not the ones shown before")
        #expect(screen.panes.map { $0.tabs.map(\.surface) } == [[1, 7], [3], [9]])
        #expect(store.pane(containing: 9)?.handle == 12)
        #expect(store.pane(provisional.handle) == nil)
        #expect(store.pendingIntents.isEmpty)
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func aRefusedMoveOfOneTabOfSeveralGoesBackToItsIndex() throws {
        let store = Self.store(Self.tree(panes: [
            PaneSnapshot(id: 10, tabs: [TabSnapshot(surface: 1), TabSnapshot(surface: 7), TabSnapshot(surface: 8)]), Self.panes[1], Self.panes[2],
        ]))
        let (intent, provisional) = try Self.intent(7, beside: 10, .bottom, in: store)
        let transaction = ClientTransactionID.generate()
        store.intend(intent, transaction: transaction)
        #expect(Self.shape(try Self.shownScreen(store).layout, new: provisional.handle) == "R0.500(D0.500(10,new),D0.500(11,12))")
        #expect(store.pane(10)?.tabs.map(\.surface) == [1, 8])
        store.rejectIntent(transaction)

        #expect(try Self.shownScreen(store).layout == Self.layout)
        #expect(store.pane(10)?.tabs.map(\.surface) == [1, 7, 8])
        #expect(try Self.shownScreen(store).panes.map(\.handle) == [10, 11, 12])
        #expect(store.mirrorViolations.isEmpty)
    }

    /// Where the store cannot show the daemon's result, the move is not shown first: it waits for the daemon.
    @Test func aMoveTheStoreCannotMirrorIsNotShownFirst() {
        let zoomed = Self.store(Self.tree(zoomed: 10))
        #expect(TabSplitMove(surface: 9, pane: 10, edge: .left, sizing: .halve).shown(in: zoomed) == nil, "a zoomed screen")

        let stacked = Self.store(Self.tree(layout: Self.split(.right, 0.5, .leaf(10), .stack(panes: [11, 12], expanded: 11))))
        #expect(TabSplitMove(surface: 7, pane: 10, edge: .left, sizing: .halve).shown(in: stacked) == nil, "a stack")

        // Tab 5 is the only tab of its screen's only pane: the daemon closes that screen.
        let alone = ScreenSnapshot(id: 3, layout: .leaf(30), panes: [PaneSnapshot(id: 30, tabs: [TabSnapshot(surface: 5)])])
        let twoScreens = Self.store(Self.tree(more: [alone]))
        #expect(TabSplitMove(surface: 5, pane: 10, edge: .left, sizing: .halve).shown(in: twoScreens) == nil, "a screen's only pane")

        let store = Self.store()
        // Its own pane's only tab: there is no pane left to split.
        #expect(TabSplitMove(surface: 9, pane: 12, edge: .left, sizing: .halve).shown(in: store) == nil, "its own pane's only tab")
        #expect(TabSplitMove(surface: 9, pane: PaneID(rawValue: 1 << 62), edge: .left, sizing: .halve).shown(in: store) == nil, "a stand-in target")
        #expect(TabSplitMove(surface: 99, pane: 10, edge: .left, sizing: .halve).shown(in: store) == nil, "a tab the store does not hold")
    }
}
