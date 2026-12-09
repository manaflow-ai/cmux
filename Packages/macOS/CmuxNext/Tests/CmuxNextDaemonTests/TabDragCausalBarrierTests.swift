import Foundation
import Testing
@testable import CmuxNextDaemon

/// Regression tests for causal tab-drag delivery and incremental structural drag deltas:
///
/// 1. `AppliedWaits` + `IntentLog`: an earlier unrelated snapshot advancing `appliedSequence`
///    below a `.resync` echo's sequence must never confirm the transaction, drop the pending
///    intent, or release a barriered `whenApplied(tx, reaching:)` waiter.
/// 2. `PaneDeltaApply.applyPaneAdded`: when incremental `move-tab-to-split` / `move-tab-to-column`
///    emits `pane-added` carrying the moved tab before `tab-changed`, the source pane immediately
///    drops the moved tab while adopting the existing `TabModel` in place — preserving `===`
///    identity, `presence`, and optimistic client state even when split across batches while
///    `Intent.splitTab` (`ProvisionalTabSplit`) is pending.
/// 3. Live `cmux-tui` same-tree daemon tests verifying causal reply ordering (`tab-changed(tx)`
///    before `ok: true`) and incremental `move-tab-to-split` / `move-tab-to-column` deltas
///    across both multi-tab and single-tab emptying source panes with zero resync snapshots.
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

    @Test func earlierInFlightSnapshotDoesNotSettleNewerBarrieredWaiterOrHeldEcho() throws {
        let (store, p1, p2, s1, s2, s3) = Self.twoPaneStore()
        let tx = ClientTransactionID.generate()
        store.intend(.moveTab(surface: s2, toPane: p2, index: 1), transaction: tx)

        var barrieredFired = 0
        var waiterSawPane: PaneID?
        var waiterSawEmptyIntents = false
        store.whenApplied(tx, reaching: 20) {
            barrieredFired += 1
            waiterSawPane = store.pane(containing: s2)?.handle
            waiterSawEmptyIntents = store.pendingIntents.isEmpty
        }

        // Event at sequence 20 needs resync -> echo is held in `AppliedWaits` at sequence 20.
        let pNew = PaneID(rawValue: 777)
        let event = Self.tabChangedUnknownPaneEvent(surface: s2, unknownPane: pNew, transaction: tx)
        #expect(store.apply(batch: [DaemonEventEnvelope(sequence: 20, event: event)]) == .resync)
        #expect(!store.confirmedTransactions.contains(tx))
        #expect(barrieredFired == 0)

        // An earlier snapshot covering only sequence 5 lands: must NOT confirm tx, settle the intent, or fire the waiter.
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
        store.apply(snapshot: staleTree)
        store.advanceAppliedSequence(to: 5)
        #expect(!store.confirmedTransactions.contains(tx), "earlier snapshot covering seq 5 must not confirm seq 20 tx")
        #expect(barrieredFired == 0, "earlier snapshot covering seq 5 must not fire barriered whenApplied(reaching: 20)")
        #expect(store.pane(containing: s2)?.handle == p2, "pending moveTab intent must stay active until seq 20 lands")

        // A later snapshot covering sequence 20 settles the intent first, then confirms tx and fires the waiter.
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
        store.apply(snapshot: coveredTree)
        store.advanceAppliedSequence(to: 20)
        #expect(store.confirmedTransactions.contains(tx))
        #expect(barrieredFired == 1)
        #expect(waiterSawPane == pNew)
        #expect(waiterSawEmptyIntents)
        #expect(store.pendingIntents.isEmpty)
        #expect(store.pane(containing: s2)?.handle == pNew)
    }

    @Test func paneAddedCarryingMovedTabDetachesFromSourceAcrossBatchesWithProvisionalSplit() throws {
        let (store, p1, p2, s1, s2, s3) = Self.twoPaneStore()
        let presence = AgentPresence(surface: s2, activity: .thinking, agent: "codex", session: "s", tool: nil, path: nil, line: nil, updatedAtMs: 1)
        store.holdPresence(presence)
        try #require(store.tab(surface: s2)?.presence == presence)

        let provisional = ProvisionalPane()
        let tx = ClientTransactionID.generate()
        let originalTab = try #require(store.tab(surface: s2))
        originalTab.expectMarkedUnread(true)
        store.intend(.splitTab(surface: s2, pane: p1, target: p2, direction: .right, provisional: provisional), transaction: tx)
        let standInPane = try #require(store.panesByHandle[provisional.handle])

        let made = PaneID(rawValue: 30)
        let movedSnap = TabSnapshot(surface: s2, title: "two")
        // Batch 1: `pane-added` carrying the moved tab arrives before `layout-changed` and `tab-changed`.
        let followup1 = store.apply(batch: [
            DaemonEventEnvelope(sequence: 1, event: .paneAdded(PaneDelta(
                workspace: WorkspaceHandle(rawValue: 1),
                screen: ScreenID(rawValue: 2),
                pane: made,
                index: 2,
                entity: PaneSnapshot(id: made, resourceID: ResourceID(rawValue: provisional.paneID), tabs: [movedSnap]),
                clientTransactionID: nil
            ))),
        ])
        #expect(followup1 == .none)
        #expect(store.panesByHandle[made] === standInPane, "provisional pane must be adopted in place")
        #expect(store.tab(surface: s2) === originalTab, "moved tab must keep exact TabModel reference identity across provisional pane-added")
        #expect(originalTab.expectsMarkedUnread(true), "client-side optimistic unread state must survive pane-added adoption")
        #expect(store.panesByHandle[p1]?.tabs.map(\.surface) == [s1], "source pane must drop the moved tab immediately on pane-added")
        #expect(store.panesByHandle[made]?.tabs.map(\.surface) == [s2], "new pane must hold one copy of the moved tab, never duplicates")
        #expect(store.tab(surface: s2)?.presence == presence, "moved tab must keep its live agent presence")
        #expect(store.mirrorViolations.isEmpty)

        // Batch 2: `layout-changed`, `selection-changed`, and `tab-changed(tx)` finish the move with zero resync.
        let nextLayout: LayoutNode = .split(
            id: SplitID(rawValue: 20),
            resourceID: ResourceID(rawValue: "split_root"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .split(id: SplitID(rawValue: 21), resourceID: ResourceID(rawValue: "split_new"), direction: .right, ratio: 0.5, a: .leaf(p2), b: .leaf(made))
        )
        let followup2 = store.apply(batch: [
            DaemonEventEnvelope(sequence: 2, event: .layoutChanged(
                screen: ScreenID(rawValue: 2),
                layout: ScreenLayoutDelta(activePane: made, layout: nextLayout),
                transaction: nil
            )),
            DaemonEventEnvelope(sequence: 3, event: .tabChanged(TabDelta(
                workspace: WorkspaceHandle(rawValue: 1),
                screen: ScreenID(rawValue: 2),
                pane: made,
                surface: s2,
                index: 0,
                entity: movedSnap,
                clientTransactionID: tx
            ))),
        ])
        #expect(followup2 == .none)
        #expect(store.confirmedTransactions.contains(tx))
        #expect(store.pendingIntents.isEmpty)
        #expect(store.tab(surface: s2) === originalTab)
        #expect(store.panesByHandle[p1]?.tabs.map(\.surface) == [s1])
        #expect(store.panesByHandle[p2]?.tabs.map(\.surface) == [s3])
        #expect(store.panesByHandle[made]?.tabs.map(\.surface) == [s2])
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func paneAddedToNewPanePreservesTabModelIdentityAndClientState() throws {
        let (store, p1, _, s1, s2, _) = Self.twoPaneStore()
        let presence = AgentPresence(surface: s2, activity: .editing, agent: "claude", session: "sess", tool: "edit", path: nil, line: nil, updatedAtMs: 42)
        store.holdPresence(presence)
        let originalTab = try #require(store.tab(surface: s2))
        let unreadMarker = TabNotification(notification: NotificationID(rawValue: 7), unread: true)
        originalTab.notification = unreadMarker
        originalTab.expectMarkedUnread(true)
        originalTab.expectNotificationRead()
        try #require(originalTab.readingNotification == unreadMarker.notification)

        let made = PaneID(rawValue: 40)
        let movedSnap = TabSnapshot(surface: s2, title: "two-moved", notification: unreadMarker)
        let followup = store.apply(batch: [
            DaemonEventEnvelope(sequence: 1, event: .paneAdded(PaneDelta(
                workspace: WorkspaceHandle(rawValue: 1),
                screen: ScreenID(rawValue: 2),
                pane: made,
                index: 2,
                entity: PaneSnapshot(id: made, resourceID: ResourceID(rawValue: "pane_new_40"), tabs: [movedSnap]),
                clientTransactionID: nil
            ))),
        ])
        #expect(followup == .none)
        let movedTab = try #require(store.tab(surface: s2))
        #expect(movedTab === originalTab, "brand-new pane-added must adopt the existing TabModel instead of constructing a fresh instance")
        #expect(movedTab.presence == presence)
        #expect(movedTab.expectsMarkedUnread(true))
        #expect(movedTab.readingNotification == unreadMarker.notification)
        #expect(!movedTab.hasUnread)
        #expect(movedTab.titleText == "two-moved")
        #expect(store.panesByHandle[p1]?.tabs.map(\.surface) == [s1])
        #expect(store.panesByHandle[made]?.tabs.map(\.surface) == [s2])
    }

    @Test func crossWorkspacePaneAddedMarksSourceWorkspaceDirtyForIncrementalSnapshot() async throws {
        let store = DaemonStore()
        let keyA = WorkspaceKey(rawValue: "00000000-0000-4000-8000-0000000000a1")
        let keyB = WorkspaceKey(rawValue: "00000000-0000-4000-8000-0000000000b2")
        let pA = PaneID(rawValue: 10), pB = PaneID(rawValue: 20), pNew = PaneID(rawValue: 21)
        let s1 = SurfaceID(rawValue: 100), s2 = SurfaceID(rawValue: 101), s3 = SurfaceID(rawValue: 200)
        let wsA = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: keyA, name: "ws-a", screens: [
            ScreenSnapshot(id: ScreenID(rawValue: 10), active: true, activePane: pA, layout: .leaf(pA), panes: [
                PaneSnapshot(id: pA, tabs: [TabSnapshot(surface: s1, title: "stay"), TabSnapshot(surface: s2, title: "move")]),
            ]),
        ])
        let wsB = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 2), key: keyB, name: "ws-b", screens: [
            ScreenSnapshot(id: ScreenID(rawValue: 20), active: true, activePane: pB, layout: .leaf(pB), panes: [
                PaneSnapshot(id: pB, tabs: [TabSnapshot(surface: s3, title: "b")]),
            ]),
        ])
        let initialTree = DaemonTree(workspaceRevision: 1, workspaces: [wsA, wsB])
        store.apply(snapshot: initialTree)

        // Move `s2` from workspace A into a brand-new pane `pNew` in workspace B via `.paneAdded`.
        let followup = store.apply(batch: [
            DaemonEventEnvelope(sequence: 1, event: .paneAdded(PaneDelta(
                workspace: WorkspaceHandle(rawValue: 2),
                screen: ScreenID(rawValue: 20),
                pane: pNew,
                index: 1,
                entity: PaneSnapshot(id: pNew, resourceID: ResourceID(rawValue: "pane_cross_ws"), tabs: [TabSnapshot(surface: s2, title: "move")]),
                clientTransactionID: nil
            ))),
        ])
        #expect(followup == .none)
        #expect(store.pane(containing: s2)?.handle == pNew)
        #expect(store.panesByHandle[pA]?.tabs.map(\.surface) == [s1])

        // Now apply an incremental snapshot matching `initialTree` (where wsA still holds s2 and
        // equals the prior snapshot memo). Because `noteSnapshotTouch` marked wsA dirty on `.paneAdded`,
        // incremental snapshot application MUST re-apply wsA instead of skipping it and losing `s2`.
        let diff = await store.snapshotDiff(of: initialTree)
        store.apply(snapshot: initialTree, diff: diff)
        #expect(store.pane(containing: s2)?.handle == pA, "source workspace must be marked dirty by cross-workspace pane-added so incremental snapshot does not drop the moved tab")
        #expect(store.panesByHandle[pA]?.tabs.map(\.surface) == [s1, s2])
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
            let barrierBeforeSplitMulti = h.store.snapshotBarrier
            let txSplitMulti = ClientTransactionID.generate()
            let splitMulti = try await h.connection.moveTabToSplit(s3, pane: p2, edge: .right, transaction: txSplitMulti)
            let splitMultiPane = try #require(splitMulti.pane)
            await h.store.applied(txSplitMulti, connection: h.connection)
            #expect(
                h.store.snapshotBarrier == barrierBeforeSplitMulti && !h.store.isResyncing && !h.store.needsResync,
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
            let barrierBeforeSplitEmpty = h.store.snapshotBarrier
            let txSplitEmpty = ClientTransactionID.generate()
            let splitEmpty = try await h.connection.moveTabToSplit(s3, pane: p1, edge: .bottom, transaction: txSplitEmpty)
            let splitEmptyPane = try #require(splitEmpty.pane)
            await h.store.applied(txSplitEmpty, connection: h.connection)
            #expect(
                h.store.snapshotBarrier == barrierBeforeSplitEmpty && !h.store.isResyncing && !h.store.needsResync,
                "emptying move-tab-to-split must apply incrementally without triggering a resync snapshot"
            )
            #expect(h.store.pane(containing: s3)?.handle == splitEmptyPane)
            #expect(h.store.pane(emptiedPane) == nil, "emptied single-tab source pane must be removed incrementally")
            let screenAfterEmpty = try #require(h.store.workspace(key: wsKey)?.screens.first)
            #expect(screenAfterEmpty.layout.paneIDs.contains(splitEmptyPane))
            #expect(!screenAfterEmpty.layout.paneIDs.contains(emptiedPane))

            // 4. Single-tab source pane move-tab-to-column:
            let emptiedPane2 = splitEmptyPane
            let barrierBeforeCol = h.store.snapshotBarrier
            let txCol = ClientTransactionID.generate()
            let colMoved = try await h.connection.moveTabToColumn(s3, target: .pane(p1), transaction: txCol)
            let colMovedPane = try #require(colMoved.pane)
            await h.store.applied(txCol, connection: h.connection)
            #expect(
                h.store.snapshotBarrier == barrierBeforeCol && !h.store.isResyncing && !h.store.needsResync,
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
