import Foundation
import Testing
@testable import CmuxNextDaemon

/// Regression tests for Bug 1 (cross-pane tab drag reappearing in source pane before moving):
///
/// 1. `DaemonStore+Events` must NEVER call `confirm(transaction)` when `followup == .resync`;
///    confirmation and `whenApplied` must wait until the covering snapshot lands, and an earlier
///    unrelated snapshot must never settle a newer waiter.
/// 2. Live `cmux-tui` same-tree daemon tests verifying causal reply ordering (`tab-changed(tx)`
///    before `ok: true`) and incremental `move-tab-to-split` / `move-tab-to-column` deltas
///    across both multi-tab and single-tab emptying source panes.
@MainActor
struct TabDragCausalBarrierTests {
    private static let workspaceKey = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000099")

    private static func twoPaneStore() -> (store: DaemonStore, p1: PaneID, p2: PaneID, s1: SurfaceID, s2: SurfaceID, s3: SurfaceID) {
        let store = DaemonStore()
        let p1 = PaneID(rawValue: 10), p2 = PaneID(rawValue: 11)
        let s1 = SurfaceID(rawValue: 100), s2 = SurfaceID(rawValue: 101), s3 = SurfaceID(rawValue: 102)
        let layout: LayoutNode = .split(
            id: SplitID(rawValue: 20),
            resourceID: ResourceID(rawValue: "split_root"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .leaf(p2)
        )
        let screen = ScreenSnapshot(
            id: ScreenID(rawValue: 2),
            active: true,
            activePane: p1,
            layout: layout,
            panes: [
                PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "one"), TabSnapshot(surface: s2, title: "two")]),
                PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s3, title: "three")]),
            ]
        )
        let ws = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: workspaceKey, name: "drag-barrier", screens: [screen])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [ws]))
        return (store, p1, p2, s1, s2, s3)
    }

    private static func tabChangedUnknownPaneEvent(surface: SurfaceID, unknownPane: PaneID, transaction: ClientTransactionID) -> DaemonEvent {
        .tabChanged(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1),
            screen: ScreenID(rawValue: 2),
            pane: unknownPane,
            surface: surface,
            index: 0,
            entity: TabSnapshot(surface: surface, title: "two"),
            clientTransactionID: transaction
        ))
    }

    @Test func resyncEventDoesNotConfirmTransactionOrReleaseWhenAppliedBeforeCoveringSnapshot() throws {
        let (store, p1, p2, s1, s2, s3) = Self.twoPaneStore()
        let tx = ClientTransactionID.generate()
        store.intend(.moveTab(surface: s2, toPane: p2, index: 1), transaction: tx)
        #expect(store.pane(containing: s2)?.handle == p2, "optimistic move puts s2 in p2")

        var waiterFired = 0
        var waiterSawPane: PaneID?
        var waiterSawEmptyIntents = false
        store.whenApplied(tx) {
            waiterFired += 1
            waiterSawPane = store.pane(containing: s2)?.handle
            waiterSawEmptyIntents = store.pendingIntents.isEmpty
        }

        // A tab-changed naming an unknown pane returns `.resync`: the store did NOT apply the move yet!
        let unknownPane = PaneID(rawValue: 999)
        let event = Self.tabChangedUnknownPaneEvent(surface: s2, unknownPane: unknownPane, transaction: tx)
        let followup = store.apply(batch: [DaemonEventEnvelope(sequence: 10, event: event)])

        #expect(followup == .resync)
        #expect(!store.confirmedTransactions.contains(tx), "a .resync event must not confirm its transaction before the covering snapshot lands")
        #expect(waiterFired == 0, "whenApplied(tx) must not fire while the store still needs a resync")
        #expect(store.pane(containing: s2)?.handle == p2, "pending moveTab intent must remain active until the covering snapshot lands")

        // Once the covering snapshot arrives with s2 in its final pane (p2 or new split pane), confirm + waiter fire.
        let pNew = unknownPane
        let splitLayout: LayoutNode = .split(
            id: SplitID(rawValue: 20),
            resourceID: ResourceID(rawValue: "split_root"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .split(id: SplitID(rawValue: 21), resourceID: ResourceID(rawValue: "split_new"), direction: .right, ratio: 0.5, a: .leaf(p2), b: .leaf(pNew))
        )
        let coveredScreen = ScreenSnapshot(
            id: ScreenID(rawValue: 2),
            active: true,
            activePane: pNew,
            layout: splitLayout,
            panes: [
                PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "one")]),
                PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s3, title: "three")]),
                PaneSnapshot(id: pNew, tabs: [TabSnapshot(surface: s2, title: "two")]),
            ]
        )
        let coveredTree = DaemonTree(workspaceRevision: 2, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: Self.workspaceKey, name: "drag-barrier", screens: [coveredScreen]),
        ])
        store.apply(snapshot: coveredTree)

        #expect(store.confirmedTransactions.contains(tx), "covering snapshot must confirm the pending transaction")
        #expect(waiterFired == 1, "whenApplied(tx) must fire once the covering snapshot applied")
        #expect(waiterSawPane == pNew, "whenApplied waiter must see the post-snapshot pane, never a stale moveTab overlay")
        #expect(waiterSawEmptyIntents, "whenApplied waiter must see pendingIntents cleared")
        #expect(store.pendingIntents.isEmpty)
        #expect(store.pane(containing: s2)?.handle == pNew)
    }

    @Test func barrieredWhenAppliedWaiterDoesNotFireOnResyncEvent() throws {
        let (store, p1, p2, s1, s2, s3) = Self.twoPaneStore()
        let tx = ClientTransactionID.generate()
        store.intend(.moveTab(surface: s2, toPane: p2, index: 1), transaction: tx)

        var fired = 0
        var waiterSawPane: PaneID?
        store.whenApplied(tx, reaching: 20) {
            fired += 1
            waiterSawPane = store.pane(containing: s2)?.handle
        }

        // A resync-triggering event at sequence 20 must NOT confirm tx or fire the barriered waiter.
        let event = Self.tabChangedUnknownPaneEvent(surface: s2, unknownPane: PaneID(rawValue: 888), transaction: tx)
        let followup = store.apply(batch: [DaemonEventEnvelope(sequence: 20, event: event)])
        #expect(followup == .resync)
        #expect(!store.confirmedTransactions.contains(tx), "a .resync event must not confirm tx before snapshot")
        #expect(fired == 0, "whenApplied(reaching: 20) must not fire when batch returned .resync")

        // Once the covering snapshot arrives with s2 in its final pane, confirmation and waiter settle.
        let pNew = PaneID(rawValue: 888)
        let newLayout: LayoutNode = .split(
            id: SplitID(rawValue: 20),
            resourceID: ResourceID(rawValue: "split_root"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .split(id: SplitID(rawValue: 22), resourceID: ResourceID(rawValue: "split_new"), direction: .right, ratio: 0.5, a: .leaf(p2), b: .leaf(pNew))
        )
        let coveredTree = DaemonTree(workspaceRevision: 2, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: Self.workspaceKey, name: "drag-barrier", screens: [
                ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pNew, layout: newLayout, panes: [
                    PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "one")]),
                    PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s3, title: "three")]),
                    PaneSnapshot(id: pNew, tabs: [TabSnapshot(surface: s2, title: "two")]),
                ]),
            ]),
        ])
        store.apply(snapshot: coveredTree)
        #expect(store.confirmedTransactions.contains(tx))
        #expect(fired == 1)
        #expect(waiterSawPane == pNew)
        #expect(store.pendingIntents.isEmpty)
        #expect(store.pane(containing: s2)?.handle == pNew)
    }

    @Test func earlierInFlightSnapshotDoesNotSettleNewerWaiterOrPendingConfirmation() throws {
        let (store, p1, p2, s1, s2, s3) = Self.twoPaneStore()
        // Simulate an unrelated resync starting at generation 1 before `tx` is even sent.
        store.snapshotGeneration &+= 1
        let earlierGeneration = store.snapshotGeneration

        let tx = ClientTransactionID.generate()
        store.intend(.moveTab(surface: s2, toPane: p2, index: 1), transaction: tx)
        var unbarrieredFired = 0
        var barrieredFired = 0
        var waiterSawPane: PaneID?
        var waiterSawEmptyIntents = false
        store.whenApplied(tx) {
            unbarrieredFired += 1
            waiterSawPane = store.pane(containing: s2)?.handle
            waiterSawEmptyIntents = store.pendingIntents.isEmpty
        }
        store.whenApplied(tx, reaching: 20) { barrieredFired += 1 }

        // Event at sequence 20 needs resync -> confirmation deferred at sequence 20, generation 1.
        let event = Self.tabChangedUnknownPaneEvent(surface: s2, unknownPane: PaneID(rawValue: 777), transaction: tx)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 20, event: event)]) == .resync)

        // The earlier snapshot (started at `earlierGeneration`, covering only sequence 5) lands.
        let staleLayout: LayoutNode = .split(
            id: SplitID(rawValue: 20),
            resourceID: ResourceID(rawValue: "split_root"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .leaf(p2)
        )
        let staleTree = DaemonTree(workspaceRevision: 1, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: Self.workspaceKey, name: "drag-barrier", screens: [
                ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: p1, layout: staleLayout, panes: [
                    PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "one"), TabSnapshot(surface: s2, title: "two")]),
                    PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s3, title: "three")]),
                ]),
            ]),
        ])
        store.apply(snapshot: staleTree, diff: nil, covering: 5, startedGeneration: earlierGeneration)
        #expect(!store.confirmedTransactions.contains(tx), "earlier snapshot covering seq 5 must not confirm seq 20 tx")
        #expect(unbarrieredFired == 0, "earlier snapshot started before waiter registration must not fire unbarriered whenApplied")
        #expect(barrieredFired == 0, "earlier snapshot covering seq 5 must not fire barriered whenApplied(reaching: 20)")

        // A later snapshot (started after `tx`, covering sequence 20) settles everything.
        store.snapshotGeneration &+= 1
        let coveringGeneration = store.snapshotGeneration
        let pNew = PaneID(rawValue: 777)
        let newLayout: LayoutNode = .split(
            id: SplitID(rawValue: 20),
            resourceID: ResourceID(rawValue: "split_root"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .split(id: SplitID(rawValue: 23), resourceID: ResourceID(rawValue: "split_new"), direction: .right, ratio: 0.5, a: .leaf(p2), b: .leaf(pNew))
        )
        let coveredTree = DaemonTree(workspaceRevision: 2, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: Self.workspaceKey, name: "drag-barrier", screens: [
                ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pNew, layout: newLayout, panes: [
                    PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "one")]),
                    PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s3, title: "three")]),
                    PaneSnapshot(id: pNew, tabs: [TabSnapshot(surface: s2, title: "two")]),
                ]),
            ]),
        ])
        store.apply(snapshot: coveredTree, diff: nil, covering: 20, startedGeneration: coveringGeneration)
        #expect(store.confirmedTransactions.contains(tx))
        #expect(unbarrieredFired == 1)
        #expect(barrieredFired == 1)
        #expect(waiterSawPane == pNew)
        #expect(waiterSawEmptyIntents)
        #expect(store.pendingIntents.isEmpty)
        #expect(store.pane(containing: s2)?.handle == pNew)
    }
}

@Suite(.enabled(if: RealBinary.isBranchBuild, "needs the same-tree cmux-tui"),
       .timeLimit(.minutes(2)), .liveDaemon)
@MainActor
struct TabDragLiveDaemonCausalTests {
    @Test func crossPaneStripSplitAndColumnMovesNeverRevertSourcePane() async throws {
        try await BranchDaemonHarness.with { h in
            let (wsKey, p1, s1) = try await h.workspaceWithTerminal("drag-causal")
            let s2 = try await h.connection.newTab(in: p1).surface
            let s3 = try await h.connection.newTab(in: p1).surface
            let splitSurface = try await h.connection.split(p1, direction: .right).surface
            let p2 = try #require(try await h.pane(of: splitSurface)?.id)
            try await h.store.waitUntil("initial two panes mirrored") {
                h.store.pane(containing: s1)?.handle == p1
                    && h.store.pane(containing: s2)?.handle == p1
                    && h.store.pane(containing: s3)?.handle == p1
                    && h.store.pane(p2) != nil
            }

            // 1. Cross-pane strip move: `moveTab` + immediate `eventSequence()` + `noteSettled` must
            //    NEVER transiently revert `s2` back to `p1` (the causal reply-before-events race).
            for round in 0..<6 {
                let target = round.isMultiple(of: 2) ? p2 : p1
                let tx = ClientTransactionID.generate()
                h.store.intend(.moveTab(surface: s2, toPane: target, index: 0), transaction: tx)
                #expect(h.store.pane(containing: s2)?.handle == target)

                _ = try await h.connection.moveTab(s2, to: target, index: 0, transaction: tx)
                let seq = try #require(await h.connection.eventSequence())
                h.store.noteSettled(tx, at: seq)
                // Immediately after noteSettled and across settling, s2 must STAY in `target`!
                #expect(
                    h.store.pane(containing: s2)?.handle == target,
                    "round \(round): move-tab reply settled at stale sequence \(seq) and reverted s2 from \(target) back to \(String(describing: h.store.pane(containing: s2)?.handle))"
                )
                await h.store.applied(tx, connection: h.connection)
                #expect(h.store.pane(containing: s2)?.handle == target)
            }

            // 2. Multi-tab move-tab-to-split: incremental deltas apply with ZERO list-workspaces resync,
            //    and once `whenApplied` fires, `s3` is already in the new split pane and layout!
            let genBeforeSplitMulti = h.store.snapshotGeneration
            let txSplitMulti = ClientTransactionID.generate()
            let splitMulti = try await h.connection.moveTabToSplit(s3, pane: p2, edge: .right, transaction: txSplitMulti)
            let splitMultiPane = try #require(splitMulti.pane)
            await h.store.applied(txSplitMulti, connection: h.connection)
            #expect(
                h.store.snapshotGeneration == genBeforeSplitMulti,
                "multi-tab move-tab-to-split must apply incrementally without triggering a resync snapshot"
            )
            #expect(
                h.store.pane(containing: s3)?.handle == splitMultiPane,
                "after whenApplied(txSplitMulti), store must already place s3 in \(splitMultiPane), got \(String(describing: h.store.pane(containing: s3)?.handle))"
            )
            let screenAfterMulti = try #require(h.store.workspace(key: wsKey)?.screens.first)
            #expect(screenAfterMulti.layout.paneIDs.contains(splitMultiPane))

            // 3. Single-tab source pane move-tab-to-split (emptying `splitMultiPane`):
            let emptiedPane = splitMultiPane
            let genBeforeSplitEmpty = h.store.snapshotGeneration
            let txSplitEmpty = ClientTransactionID.generate()
            let splitEmpty = try await h.connection.moveTabToSplit(s3, pane: p1, edge: .bottom, transaction: txSplitEmpty)
            let splitEmptyPane = try #require(splitEmpty.pane)
            await h.store.applied(txSplitEmpty, connection: h.connection)
            #expect(
                h.store.snapshotGeneration == genBeforeSplitEmpty,
                "emptying move-tab-to-split must apply incrementally without triggering a resync snapshot"
            )
            #expect(h.store.pane(containing: s3)?.handle == splitEmptyPane)
            #expect(h.store.pane(emptiedPane) == nil, "emptied single-tab source pane must be removed incrementally")
            let screenAfterEmpty = try #require(h.store.workspace(key: wsKey)?.screens.first)
            #expect(screenAfterEmpty.layout.paneIDs.contains(splitEmptyPane))
            #expect(!screenAfterEmpty.layout.paneIDs.contains(emptiedPane))

            // 4. Single-tab source pane move-tab-to-column:
            let emptiedPane2 = splitEmptyPane
            let genBeforeCol = h.store.snapshotGeneration
            let txCol = ClientTransactionID.generate()
            let colMoved = try await h.connection.moveTabToColumn(s3, target: .pane(p1), transaction: txCol)
            let colMovedPane = try #require(colMoved.pane)
            await h.store.applied(txCol, connection: h.connection)
            #expect(
                h.store.snapshotGeneration == genBeforeCol,
                "emptying move-tab-to-column must apply incrementally without triggering a resync snapshot"
            )
            #expect(h.store.pane(containing: s3)?.handle == colMovedPane)
            #expect(h.store.pane(emptiedPane2) == nil, "emptied single-tab source pane must be removed on move-tab-to-column")
            let screenAfterCol = try #require(h.store.workspace(key: wsKey)?.screens.first)
            #expect(screenAfterCol.layout.paneIDs.contains(colMovedPane))
            #expect(!screenAfterCol.layout.paneIDs.contains(emptiedPane2))
        }
    }
}
