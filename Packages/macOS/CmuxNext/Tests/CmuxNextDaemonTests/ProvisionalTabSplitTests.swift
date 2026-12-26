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
