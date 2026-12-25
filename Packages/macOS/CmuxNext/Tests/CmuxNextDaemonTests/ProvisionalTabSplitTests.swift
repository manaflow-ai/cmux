import Foundation
import Testing
@testable import CmuxNextDaemon

/// Move Tab to New Split (`move-tab-to-split {pane_id}`, `tab-split-client-pane-v1`): the new pane showed only at
/// the daemon's reply, 26 to 35 ms after the key in a 30-workspace session and 164 to 184 ms in a 1,500-workspace
/// one, while the handler itself took 0.5 ms. With `Intent.splitTab` the pane is in the store's visible records,
/// holding the tab, in the input's turn, and a refusal takes it out and puts the tab back where it was.
@MainActor
struct ProvisionalTabSplitTests {
    private static let pane = PaneID(rawValue: 3)
    private static let first = SurfaceID(rawValue: 4), second = SurfaceID(rawValue: 5)
    private static let key = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000007")

    /// One pane holding `tabs`, alone on its screen.
    private static func store(tabs: [SurfaceID] = [first, second]) -> DaemonStore {
        let store = DaemonStore()
        let tree = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: key, name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane, layout: .leaf(pane),
                                     panes: [PaneSnapshot(id: pane, tabs: tabs.map { TabSnapshot(surface: $0) })])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [tree]))
        return store
    }

    /// The public ids of the splits in `node`, outermost first (nil: a split with no public id).
    private static func splits(_ node: LayoutNode) -> [String?] {
        guard case .split(_, let resourceID, _, _, let a, let b) = node else { return [] }
        return [resourceID?.rawValue] + splits(a) + splits(b)
    }

    private static func screen(_ store: DaemonStore) throws -> ScreenModel {
        try #require(store.workspace(id: key.rawValue)?.screens.first)
    }

    /// The new pane is in the records, holding the moved tab, when `intend` returns (the handler's turn), on the side
    /// the daemon puts it; the tab's pane keeps its other tab. A refusal takes the pane out and the tab is back at
    /// its index, for the first tab of the pane as for the last.
    /// `place`: 0 right, 1 left, 2 down, 3 up (the new pane before the target for left and up); `tab`: the pane's first or second tab.
    @Test(arguments: [0, 1, 2, 3], [0, 1])
    func theNewPaneHoldsTheTabInTheInputsTurnAndARefusalPutsTheTabBack(_ place: Int, _ tab: Int) throws {
        let direction: SplitDirection = place < 2 ? .right : .down, before = place % 2 == 1
        let moved = tab == 0 ? Self.first : Self.second
        let store = Self.store()
        let provisional = ProvisionalPane().placed(before: before)
        let transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: moved, pane: Self.pane, target: Self.pane, direction: direction, provisional: provisional),
                     transaction: transaction)

        // No await since `intend`: this is the turn of the input.
        let shown = try Self.screen(store)
        let stayed = moved == Self.first ? Self.second : Self.first
        #expect(shown.panes.map(\.handle) == (before ? [provisional.handle, Self.pane] : [Self.pane, provisional.handle]),
                "the new pane is not in the records in the input's turn")
        #expect(shown.layout == .split(id: nil, resourceID: ResourceID(rawValue: provisional.splitID), direction: direction, ratio: 0.5,
                                       a: .leaf(before ? provisional.handle : Self.pane), b: .leaf(before ? Self.pane : provisional.handle)))
        #expect(store.panesByHandle[provisional.handle]?.tabs.map(\.surface) == [moved], "the tab did not move into the new pane")
        #expect(store.panesByHandle[provisional.handle]?.resourceID?.rawValue == provisional.paneID)
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [stayed])
        #expect(store.pane(containing: moved)?.handle == provisional.handle)
        #expect(store.mirrorViolations.isEmpty)

        // The daemon refuses: the stand-in goes away and the tab is where it was.
        store.rejectIntent(transaction)
        let after = try Self.screen(store)
        #expect(after.layout == .leaf(Self.pane) && after.columns.isEmpty)
        #expect(after.panes.map(\.handle) == [Self.pane], "the refused move left its stand-in pane")
        #expect(store.panesByHandle[provisional.handle] == nil)
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first, Self.second], "the tab is not back at its index")
        #expect(store.pane(containing: moved)?.handle == Self.pane)
        #expect(store.pendingIntents.isEmpty)
        #expect(store.mirrorViolations.isEmpty)
    }

    /// The daemon's pane under the minted id takes the stand-in's model over in place (`pane-added` comes before the
    /// tab's move and before the layout that places the pane), and the move settles on the daemon's layout.
    ///
    /// The daemon takes the pane's id, not the split's: its layout names the new split by its own public id. At every
    /// step the records hold two panes and one split, never the stand-in's split beside the daemon's: the apply that
    /// brings the daemon's layout takes the stand-in's split out and shows the daemon's, with the same two panes.
    @Test func theDaemonsPaneTakesTheStandInOverInPlace() throws {
        let store = Self.store()
        let provisional = ProvisionalPane()
        let transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: Self.second, pane: Self.pane, target: Self.pane, direction: .right, provisional: provisional),
                     transaction: transaction)
        let shown = try #require(store.panesByHandle[provisional.handle])
        let made = PaneID(rawValue: 9)
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .paneAdded(PaneDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: made, index: 1,
            entity: PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID), tabs: []),
            clientTransactionID: nil)))])
        #expect(store.panesByHandle[made] === shown, "the daemon's pane is a new model")
        #expect(store.panesByHandle[provisional.handle] == nil, "the stand-in shows beside the daemon's pane")
        #expect(store.panesByHandle[made]?.tabs.map(\.surface) == [Self.second], "the tab left the new pane between the daemon's events")
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first])
        #expect(try Self.screen(store).layout.paneIDs == [Self.pane, made], "the screen showed unsplit before the daemon's layout")
        #expect(try Self.screen(store).panes.map(\.handle) == [Self.pane, made], "a third pane showed beside the daemon's")
        #expect(Self.splits(try Self.screen(store).layout) == [provisional.splitID], "not one split, the stand-in's, before the daemon's layout")
        #expect(store.pendingIntents.count == 1)

        let daemonSplit = "split_" + String(repeating: "d", count: 32)
        let layout = LayoutNode.split(id: SplitID(rawValue: 10), resourceID: ResourceID(rawValue: daemonSplit), direction: .right, ratio: 0.5,
                                      a: .leaf(Self.pane), b: .leaf(made))
        let tree = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: Self.key, name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: made, layout: layout,
                                     panes: [PaneSnapshot(id: Self.pane, tabs: [TabSnapshot(surface: Self.first)]),
                                             PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID),
                                                          tabs: [TabSnapshot(surface: Self.second)])])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 2, workspaces: [tree]))
        // The daemon's layout is in: before the reply settles the move, the records already show the daemon's split alone.
        #expect(Self.splits(try Self.screen(store).layout) == [daemonSplit], "the stand-in's split outlived the daemon's layout")
        #expect(try Self.screen(store).panes.map(\.handle) == [Self.pane, made])
        #expect(store.panesByHandle.keys.allSatisfy { !ProvisionalPane.isStandIn($0) }, "a stand-in pane is left beside the daemon's")
        store.noteSettled(transaction, at: 0)
        #expect(store.pendingIntents.isEmpty, "the move still waits after the daemon placed its pane")
        #expect(Self.splits(try Self.screen(store).layout) == [daemonSplit])
        #expect(try Self.screen(store).layout == layout)
        #expect(store.panesByHandle[made]?.tabs.map(\.surface) == [Self.second])
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first])
        #expect(store.mirrorViolations.isEmpty)
    }

    /// Open as Page right after Edit Source opened nothing: the editor's split had settled, but the window still held
    /// the stand-in pane's record (a snapshot brings the daemon's pane as a new one), and a create on that handle was
    /// refused as "the pane it was for was not created". It names the daemon's pane, however that pane came, until the
    /// pane closes.
    @Test(arguments: [true, false])
    func aCreateOnTheStandInAfterTheMoveSettledNamesTheDaemonsPane(_ bySnapshot: Bool) async throws {
        let store = Self.store()
        let provisional = ProvisionalPane(), transaction = ClientTransactionID.generate(), made = PaneID(rawValue: 9)
        store.intend(.splitTab(surface: Self.second, pane: Self.pane, target: Self.pane, direction: .right, provisional: provisional),
                     transaction: transaction)
        if !bySnapshot {
            _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .paneAdded(PaneDelta(
                workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: made, index: 1,
                entity: PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID), tabs: []),
                clientTransactionID: nil)))])
        }
        let layout = LayoutNode.split(id: SplitID(rawValue: 10), resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(Self.pane), b: .leaf(made))
        store.apply(snapshot: DaemonTree(workspaceRevision: 2, workspaces: [WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: Self.key, name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: made, layout: layout,
                                     panes: [PaneSnapshot(id: Self.pane, tabs: [TabSnapshot(surface: Self.first)]),
                                             PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID),
                                                          tabs: [TabSnapshot(surface: Self.second)])])])]))
        store.noteSettled(transaction, at: 0)
        #expect(store.pendingIntents.isEmpty, "the move still waits after the daemon placed its pane")

        #expect(try await store.daemonTarget(provisional.handle) == made, "a create on the settled stand-in lost its pane")
        #expect(store.daemonPane(takingOver: provisional.handle) == made)

        // The pane closed since: nothing to name, so the create is refused, never sent elsewhere.
        store.apply(snapshot: DaemonTree(workspaceRevision: 3, workspaces: [WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: Self.key, name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: Self.pane, layout: .leaf(Self.pane),
                                     panes: [PaneSnapshot(id: Self.pane, tabs: [TabSnapshot(surface: Self.first)])])])]))
        await #expect(throws: PendingPaneNotCreated.self) { try await store.daemonTarget(provisional.handle) }
    }

    /// A create on the stand-in of a refused move stays refused: no daemon pane was made for it.
    @Test func aCreateOnTheStandInOfARefusedMoveIsRefused() async throws {
        let store = Self.store()
        let provisional = ProvisionalPane(), transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: Self.second, pane: Self.pane, target: Self.pane, direction: .right, provisional: provisional),
                     transaction: transaction)
        store.rejectIntent(transaction)
        await #expect(throws: PendingPaneNotCreated.self) { try await store.daemonTarget(provisional.handle) }
    }

    /// A refusal that comes after the daemon's records moved on (another client's tab arrived in the pane) still puts
    /// the tab back in its pane and takes the stand-in out.
    @Test func aRefusalAfterTheRecordsChangedStillPutsTheTabBack() throws {
        let store = Self.store()
        let provisional = ProvisionalPane()
        let transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: Self.second, pane: Self.pane, target: Self.pane, direction: .down, provisional: provisional),
                     transaction: transaction)
        let other = SurfaceID(rawValue: 6)
        let tree = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: Self.key, name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: Self.pane, layout: .leaf(Self.pane),
                                     panes: [PaneSnapshot(id: Self.pane, tabs: [Self.first, Self.second, other].map { TabSnapshot(surface: $0) })])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 2, workspaces: [tree]))
        #expect(store.panesByHandle[provisional.handle]?.tabs.map(\.surface) == [Self.second], "the pending move stopped showing after a snapshot")
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first, other])

        store.rejectIntent(transaction)
        #expect(try Self.screen(store).panes.map(\.handle) == [Self.pane])
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first, Self.second, other])
        #expect(store.pendingIntents.isEmpty)
        #expect(store.mirrorViolations.isEmpty)
    }

    /// A zoomed screen shows one pane: the move shows nothing there and waits for the daemon's layout.
    @Test func aZoomedScreenShowsNoStandIn() throws {
        let store = Self.store()
        store.intend(.zoomPane(pane: Self.pane, zoomed: true), transaction: .generate())
        try #require(try Self.screen(store).zoomedPane == Self.pane, "SETUP: the screen is not zoomed")
        let transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: Self.second, pane: Self.pane, target: Self.pane, direction: .right, provisional: ProvisionalPane()),
                     transaction: transaction)
        #expect(try Self.screen(store).panes.map(\.handle) == [Self.pane], "a stand-in pane showed on a zoomed screen")
        #expect(try Self.screen(store).layout == .leaf(Self.pane))
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first, Self.second])
        store.rejectIntent(transaction)
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first, Self.second])
        #expect(store.mirrorViolations.isEmpty)
    }

    /// A pane's only tab is not split out (the daemon refuses that move without a respawn): the intent shows nothing,
    /// so no pane shows empty and nothing has to be taken back.
    @Test func aPanesOnlyTabShowsNoStandIn() throws {
        let store = Self.store(tabs: [Self.first])
        let provisional = ProvisionalPane()
        let transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: Self.first, pane: Self.pane, target: Self.pane, direction: .right, provisional: provisional),
                     transaction: transaction)
        #expect(try Self.screen(store).panes.map(\.handle) == [Self.pane])
        #expect(try Self.screen(store).layout == .leaf(Self.pane))
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first])
        store.rejectIntent(transaction)
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first])
        #expect(store.pendingIntents.isEmpty)
        #expect(store.mirrorViolations.isEmpty)
    }
}

/// A pane's only tab dropped on an edge of another pane (a drag's drop): the pane leaves. The new pane shows in the
/// drop's turn, holding the tab, and the tab's pane holds none until the daemon's tree drops it (its window hides it in
/// that turn). Before, such a drop showed nothing until the daemon's reply.
extension ProvisionalTabSplitTests {
    private static let other = PaneID(rawValue: 8), third = PaneID(rawValue: 12), fourth = PaneID(rawValue: 13)
    private static let screenID = ScreenID(rawValue: 2)

    private static func leaf(_ pane: PaneID) -> LayoutNode { .leaf(pane) }
    private static func split(_ direction: SplitDirection, _ a: LayoutNode, _ b: LayoutNode, id: UInt64 = 40) -> LayoutNode {
        .split(id: SplitID(rawValue: id), resourceID: nil, direction: direction, ratio: 0.5, a: a, b: b)
    }

    /// The one tab of each pane: `first` is `pane`'s, the tab that is dropped.
    private static let tabs: [PaneID: SurfaceID] = [pane: first, other: second, third: SurfaceID(rawValue: 6), fourth: SurfaceID(rawValue: 7)]

    /// `pane` holding its one tab (`first`) and every other pane of `layout` holding one of its own, on one screen.
    private static func store(layout: LayoutNode, columns: [ColumnSnapshot] = []) -> DaemonStore {
        let store = DaemonStore()
        let panes = layout.paneIDs.map { id in PaneSnapshot(id: id, tabs: tabs[id].map { [TabSnapshot(surface: $0)] } ?? []) }
        let tree = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: key, name: "1",
                                     screens: [ScreenSnapshot(id: screenID, active: true, activePane: pane, layout: layout, columns: columns, panes: panes)])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [tree]))
        return store
    }

    /// The new pane is in the records beside the pane it was dropped on, holding the tab, when `intend` returns; the
    /// tab's pane holds no tab and keeps its place in the tree, which is the daemon's until its layout lands. A refusal
    /// takes the new pane out and the tab is back in its pane.
    /// `place`: 0 right, 1 left, 2 down, 3 up (the new pane before the target for left and up).
    @Test(arguments: [0, 1, 2, 3])
    func aPanesOnlyTabMovesToAnEdgeOfAnotherPaneInTheInputsTurnAndARefusalPutsItBack(_ place: Int) throws {
        let direction: SplitDirection = place < 2 ? .right : .down, before = place % 2 == 1
        let sideBySide = Self.split(.right, Self.leaf(Self.pane), Self.leaf(Self.other))
        let store = Self.store(layout: sideBySide)
        let provisional = ProvisionalPane().placed(before: before)
        let transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: Self.first, pane: Self.pane, target: Self.other, direction: direction, provisional: provisional),
                     transaction: transaction)

        // No await since `intend`: this is the turn of the input.
        let shown = try Self.screen(store)
        #expect(store.panesByHandle[provisional.handle]?.tabs.map(\.surface) == [Self.first], "the tab did not move into the new pane")
        #expect(store.pane(containing: Self.first)?.handle == provisional.handle)
        #expect(store.panesByHandle[Self.pane]?.tabs.isEmpty == true, "the tab's pane still holds it")
        #expect(shown.panes.map(\.handle) == [Self.pane] + (before ? [provisional.handle, Self.other] : [Self.other, provisional.handle]),
                "the new pane is not in the records beside the pane it was dropped on")
        #expect(shown.layout.paneIDs == [Self.pane] + (before ? [provisional.handle, Self.other] : [Self.other, provisional.handle]))
        #expect(store.pendingIntents.count == 1)
        #expect(store.mirrorViolations.isEmpty)

        store.rejectIntent(transaction)
        let after = try Self.screen(store)
        #expect(after.layout == sideBySide, "the refused drop left its split")
        #expect(after.panes.map(\.handle) == [Self.pane, Self.other], "the refused drop left its stand-in pane")
        #expect(store.panesByHandle[provisional.handle] == nil)
        #expect(store.panesByHandle[Self.pane]?.tabs.map(\.surface) == [Self.first], "the tab is not back in its pane")
        #expect(store.pendingIntents.isEmpty)
        #expect(store.mirrorViolations.isEmpty)
    }

    /// The daemon's answer, as its events bring it: its pane under the minted id, then the tab's move with the drop's
    /// transaction, and only then (a snapshot) the tree without the emptied pane. At every step the new pane holds the
    /// tab and is placed beside its target, and no stand-in shows beside the daemon's pane.
    @Test func theDaemonsRecordsTakeTheMoveOfAPanesOnlyTabOver() throws {
        let store = Self.store(layout: Self.split(.right, Self.leaf(Self.pane), Self.leaf(Self.other)))
        let provisional = ProvisionalPane()
        let transaction = ClientTransactionID.generate()
        store.intend(.splitTab(surface: Self.first, pane: Self.pane, target: Self.other, direction: .down, provisional: provisional),
                     transaction: transaction)
        let shown = try #require(store.panesByHandle[provisional.handle])
        let made = PaneID(rawValue: 9)
        _ = store.apply(batch: [
            DaemonEventEnvelope(sequence: 1, event: .paneAdded(PaneDelta(
                workspace: WorkspaceHandle(rawValue: 1), screen: Self.screenID, pane: made, index: 2,
                entity: PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID), tabs: []), clientTransactionID: nil))),
            DaemonEventEnvelope(sequence: 2, event: .tabChanged(TabDelta(
                workspace: WorkspaceHandle(rawValue: 1), screen: Self.screenID, pane: made, surface: Self.first, index: 0,
                entity: TabSnapshot(surface: Self.first), clientTransactionID: transaction))),
        ])
        #expect(store.panesByHandle[made] === shown, "the daemon's pane is a new model")
        #expect(store.panesByHandle[provisional.handle] == nil, "the stand-in shows beside the daemon's pane")
        #expect(store.panesByHandle[made]?.tabs.map(\.surface) == [Self.first], "the tab left the new pane between the daemon's events")
        #expect(store.panesByHandle[Self.pane]?.tabs.isEmpty == true)
        #expect(try Self.screen(store).layout.paneIDs == [Self.pane, Self.other, made], "the new pane lost its place before the daemon's layout")
        #expect(store.pendingIntents.count == 1, "the drop settled before the daemon's layout placed its pane")

        let layout = Self.split(.down, Self.leaf(Self.other), Self.leaf(made), id: 41)
        let tree = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: Self.key, name: "1",
            screens: [ScreenSnapshot(id: Self.screenID, active: true, activePane: made, layout: layout,
                                     panes: [PaneSnapshot(id: Self.other, tabs: [TabSnapshot(surface: Self.second)]),
                                             PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID),
                                                          tabs: [TabSnapshot(surface: Self.first)])])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 2, workspaces: [tree]))
        store.noteSettled(transaction, at: 0)
        #expect(store.pendingIntents.isEmpty, "the drop still waits after the daemon placed its pane")
        #expect(try Self.screen(store).layout == layout)
        #expect(try Self.screen(store).panes.map(\.handle) == [Self.other, made])
        #expect(store.panesByHandle[Self.pane] == nil, "the emptied pane outlived the daemon's tree")
        #expect(store.panesByHandle[made]?.tabs.map(\.surface) == [Self.first])
        #expect(store.panesByHandle.keys.allSatisfy { !ProvisionalPane.isStandIn($0) }, "a stand-in pane is left beside the daemon's")
        #expect(store.mirrorViolations.isEmpty)
    }

    /// What `tabSplitLeavesShownSizes` answers for a drop of `pane`'s only tab on `target`, in `layout`.
    private static func leaves(_ layout: LayoutNode, on target: PaneID, _ direction: SplitDirection, sizing: SplitSizingPolicy = .even,
                               columns: [ColumnSnapshot] = [], fits: Bool = false) -> Bool {
        store(layout: layout, columns: columns)
            .tabSplitLeavesShownSizes(emptying: pane, target: target, direction: direction, sizing: sizing, fitsColumns: fits)
    }

    /// The window shows such a drop only when the sizes it shows are the ones the daemon then makes. The daemon
    /// equalizes the new pane's chain once more after the emptied pane left: that changes sizes when the pane's leaving
    /// joined two runs of panes along the new split's direction, so that drop waits for the daemon.
    @Test func aDropOfAnOnlyTabShowsOnlyWhereTheDaemonKeepsTheShownSizes() {
        let pane = Self.leaf(Self.pane), other = Self.leaf(Self.other), third = Self.leaf(Self.third), fourth = Self.leaf(Self.fourth)
        // Two panes, side by side or one above the other: the pane that stays is split, nothing joins.
        #expect(Self.leaves(Self.split(.right, pane, other), on: Self.other, .down))
        #expect(Self.leaves(Self.split(.right, pane, other), on: Self.other, .right))
        #expect(Self.leaves(Self.split(.down, pane, other), on: Self.other, .right))
        // Three in a row, the first dropped under the second: the row's two panes left share it again, as a close leaves them.
        #expect(Self.leaves(Self.split(.right, pane, Self.split(.right, other, third, id: 41)), on: Self.other, .down))
        // A pane beside a column of two, the upper one dropped beside the lower: the lower pane's new split joins the row
        // it was in, which the daemon then shares out in thirds; the window would show a half and two quarters.
        let column = Self.split(.right, third, Self.split(.down, pane, other, id: 41))
        #expect(!Self.leaves(column, on: Self.other, .right), "a drop that joins two runs showed")
        #expect(Self.leaves(column, on: Self.other, .right, sizing: .halve), "nothing is equalized under halving")
        #expect(Self.leaves(column, on: Self.other, .down), "a drop along the pane's own run joins nothing")
        // The same with a split along the drop's direction in the pane's place: its panes join the row.
        let wide = Self.split(.right, third, Self.split(.down, pane, Self.split(.right, other, fourth, id: 42), id: 41))
        #expect(!Self.leaves(wide, on: Self.third, .right), "a drop that joins two runs showed")
        #expect(Self.leaves(wide, on: Self.third, .down))
        // The pane's own edge is another move (a respawn), and a pane the tree does not hold has nothing to show.
        #expect(!Self.leaves(Self.split(.right, pane, other), on: Self.pane, .down))
        #expect(!Self.leaves(Self.split(.right, pane, other), on: Self.third, .down))
    }

    /// A column's only pane takes its column with it. With fixed column widths the columns left keep theirs, as the
    /// daemon leaves them; with widths fit to the screen the window would share it out again and the daemon would not,
    /// so that drop waits. A dock's pane and a pane in a column with rows wait too.
    @Test func aDropThatEmptiesAColumnShowsOnlyWhereTheColumnsLeftKeepTheirWidths() {
        let pane = Self.leaf(Self.pane), other = Self.leaf(Self.other), third = Self.leaf(Self.third)
        let compat = Self.split(.right, pane, other)
        func column(_ id: UInt64, _ layout: LayoutNode, dock: DockSnapshot? = nil) -> ColumnSnapshot {
            ColumnSnapshot(id: ColumnID(rawValue: id), width: 0.5, layout: layout, dock: dock)
        }
        let two = [column(20, pane), column(21, other)]
        #expect(Self.leaves(compat, on: Self.other, .down, columns: two))
        #expect(!Self.leaves(compat, on: Self.other, .down, columns: two, fits: true), "a drop the window would size by itself showed")
        // The pane shares its column: the column stays, and its tree is the one the pane leaves.
        let shared = Self.split(.right, Self.split(.down, pane, third, id: 41), other)
        #expect(Self.leaves(shared, on: Self.other, .down, columns: [column(20, Self.split(.down, pane, third, id: 41)), column(21, other)], fits: true))
        // A dock's only pane, and a pane in a column with rows.
        let docked = [column(20, pane, dock: DockSnapshot(edge: .left, mode: .docked)), column(21, other)]
        #expect(!Self.leaves(compat, on: Self.other, .down, columns: docked), "a drop that empties a dock showed")
        var rows = column(20, Self.split(.down, pane, third, id: 41))
        rows.rows = [RowSnapshot(id: RowID(rawValue: 30), height: 500, layout: pane), RowSnapshot(id: RowID(rawValue: 31), height: 500, layout: third)]
        #expect(!Self.leaves(shared, on: Self.other, .down, columns: [rows, column(21, other)]), "a drop out of a column with rows showed")
    }
}
