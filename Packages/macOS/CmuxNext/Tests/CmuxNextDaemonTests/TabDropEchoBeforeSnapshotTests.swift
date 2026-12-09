import Foundation
import Testing
@testable import CmuxNextDaemon

/// A tab dropped on a pane's edge (`move-tab-to-split`; a new column and a new workspace report the same way) with a
/// daemon whose snapshot is slow (Aziz 2026-12-07, 1,480 workspaces: "when a tab moves for any reason it reappears
/// before moving into the new place"). The daemon's `tab-changed` echo names a pane the records have never held, so
/// the store resyncs. Whatever waits for the move's result (`whenApplied`: a drag ending its presentation, the
/// split's sizing) ran on that echo, on records that still held the tab in its old pane, and the tab was drawn back
/// there until the snapshot landed. The snapshot here lands only when the test applies it, so the gap is as long as
/// the test makes it.
@MainActor
struct TabDropEchoBeforeSnapshotTests {
    private static let source = PaneID(rawValue: 10)
    private static let split = PaneID(rawValue: 11)
    private static let moved = SurfaceID(rawValue: 7)
    private static let movedTab = TabSnapshot(surface: moved, terminalID: "70", kind: .pty, title: "vim")

    /// Pane 10 holds surfaces 1 and 7; with `dropped`, surface 7 is alone in a new pane 11 below it.
    private static func tree(dropped: Bool = false) -> DaemonTree {
        let panes = dropped
            ? [PaneSnapshot(id: source, tabs: [TabSnapshot(surface: 1)]), PaneSnapshot(id: split, tabs: [movedTab])]
            : [PaneSnapshot(id: source, tabs: [TabSnapshot(surface: 1), movedTab])]
        let layout: LayoutNode = dropped
            ? .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(source), b: .leaf(split)) : .leaf(source)
        return DaemonTree(workspaceRevision: 1, workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "workspace-1", screens: [
                ScreenSnapshot(id: 100, active: true, activePane: source, layout: layout, panes: panes),
            ]),
        ])
    }

    private static func store() -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: tree())
        return store
    }

    /// What the daemon emits for the drop (cmux-tui `commit_tab_drag_keyed`): `tree-changed`, then the moved tab's
    /// `tab-changed` with the drag's transaction, naming the new pane.
    private static func dropEvents(_ transaction: ClientTransactionID) -> [DaemonEventEnvelope] {
        [DaemonEventEnvelope(sequence: 1, event: .treeChanged(transaction: nil)),
         DaemonEventEnvelope(sequence: 2, event: .tabChanged(TabDelta(workspace: 1, screen: 100, pane: split, surface: moved, index: 0,
                                                                      entity: movedTab, clientTransactionID: transaction)))]
    }

    /// The reply comes before the events (`replyFirst`), or after them. Either way nothing that waits for the result
    /// runs while the records still hold the tab in its old pane.
    @Test(arguments: [true, false])
    func theDropIsNotAppliedUntilItsSnapshotLands(replyFirst: Bool) {
        let store = Self.store()
        let transaction = ClientTransactionID.generate()
        var seenIn: [PaneID?] = []
        // The drag's wait after the reply: the reply's event barrier is the echo's sequence.
        let wait = { store.whenApplied(transaction, reaching: 2) { seenIn.append(store.pane(containing: Self.moved)?.handle) } }

        if replyFirst { wait() }
        #expect(store.apply(batch: Self.dropEvents(transaction)) == .resync)
        if !replyFirst { wait() }
        // The slow part: the snapshot is still on its way. The records hold the old place, so nothing ran.
        #expect(store.pane(containing: Self.moved)?.handle == Self.source)
        #expect(seenIn.isEmpty, "the move's waiter ran on the records from before the move")
        #expect(!store.confirmedTransactions.contains(transaction))

        // The snapshot lands (the resync applies it, then advances to its barrier).
        store.apply(snapshot: Self.tree(dropped: true))
        store.advanceAppliedSequence(to: 2)
        #expect(seenIn == [Self.split])
        #expect(store.confirmedTransactions.contains(transaction))
    }

    /// A waiter without a barrier (the split's sizing): the next snapshot runs it, not the echo.
    @Test func aWaiterWithoutABarrierRunsWithTheSnapshot() {
        let store = Self.store()
        let transaction = ClientTransactionID.generate()
        var seenIn: [PaneID?] = []
        store.whenApplied(transaction) { seenIn.append(store.pane(containing: Self.moved)?.handle) }
        _ = store.apply(batch: Self.dropEvents(transaction))
        #expect(seenIn.isEmpty)
        store.apply(snapshot: Self.tree(dropped: true))
        #expect(seenIn == [Self.split])
    }

    /// An echo with no sequence (one event applied alone) waits for the next snapshot too.
    @Test func anEchoWithoutASequenceConfirmsWithTheNextSnapshot() {
        let store = Self.store()
        let transaction = ClientTransactionID.generate()
        var ran = 0
        #expect(store.apply(Self.dropEvents(transaction)[1].event) == .resync)
        store.whenApplied(transaction, reaching: 9) { ran += 1 }
        #expect(ran == 0)
        store.apply(snapshot: Self.tree(dropped: true))
        #expect(ran == 1)
        #expect(store.confirmedTransactions.contains(transaction))
    }

    /// A connection replaced during the wait numbers its events anew: its first snapshot confirms the echo.
    @Test func aNewConnectionsFirstSnapshotConfirmsTheEcho() {
        let store = Self.store()
        let transaction = ClientTransactionID.generate()
        var ran = 0
        _ = store.apply(batch: Self.dropEvents(transaction))
        store.beginConnection()
        store.whenApplied(transaction) { ran += 1 }
        #expect(ran == 0)
        store.apply(snapshot: Self.tree(dropped: true))
        #expect(ran == 1)
    }

    /// An echo the store applies exactly (a move between panes it holds) still confirms in its own batch.
    @Test func anEchoTheStoreAppliesConfirmsAtOnce() {
        let store = DaemonStore()
        store.apply(snapshot: Self.tree(dropped: true))
        let transaction = ClientTransactionID.generate()
        var seenIn: [PaneID?] = []
        store.whenApplied(transaction, reaching: 5) { seenIn.append(store.pane(containing: Self.moved)?.handle) }
        let back = TabDelta(workspace: 1, screen: 100, pane: Self.source, surface: Self.moved, index: 1, entity: Self.movedTab,
                            clientTransactionID: transaction)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabChanged(back))]) == .none)
        #expect(seenIn == [Self.source])
    }
}
