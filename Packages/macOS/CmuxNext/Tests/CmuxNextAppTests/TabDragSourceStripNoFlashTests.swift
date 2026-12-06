import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextLayout
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// End-to-end app-layer regression tests for Bug 1:
/// 1. When dragging a tab from pane 1 to pane 2 / a new split, `sourceStrip.presentedTabIDs` must
///    NEVER transiently re-show the dragged tab before it lands — including inside `release:`
///    (matching real `TabDragSession.swift` calling `syncStripFromStore()` then `endPresentation`)
///    and across `.resync` + earlier unrelated in-flight snapshots.
/// 2. `PanePaintHold.begin` must not schedule a stale deadline timer if `whenFirstPainted`
///    invokes its callback synchronously (as `TerminalHostView.whenRevealPainted` can on cross-pane moves).
@MainActor @Suite(.closesItsWindows)
struct TabDragSourceStripNoFlashTests {
    private final class SyncFirstPaintView: NSView, PaneFirstPaintGated {
        var awaitsFirstPaint = true
        var neverPainted = false
        var paintHoldLimit: Duration? { .milliseconds(100) }
        func whenFirstPainted(_ body: @escaping () -> Void) {
            awaitsFirstPaint = false
            body()
        }
    }

    @Test func sourceStripNeverReshowsDraggedTabDuringResyncOrEarlierSnapshot() throws {
        let p1 = DaemonPaneID(rawValue: 1), p2 = DaemonPaneID(rawValue: 2)
        let s1 = SurfaceID(rawValue: 101), s2 = SurfaceID(rawValue: 102), s3 = SurfaceID(rawValue: 201)
        let initialLayout: LayoutNode = .split(
            id: DaemonSplitID(rawValue: 10),
            resourceID: ResourceID(rawValue: "s10"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .leaf(p2)
        )
        let initialTree = DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "drag", screens: [
                ScreenSnapshot(id: 1, active: true, activePane: p1, layout: initialLayout, panes: [
                    PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "A"), TabSnapshot(surface: s2, title: "Dragged")]),
                    PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s3, title: "B")]),
                ]),
            ]),
        ])

        let shown = try PaneCloseControllerTests.Shown(tree: initialTree)
        defer { shown.end() }

        let sourcePane = try shown.controller(1)
        let destPane = try shown.controller(2)
        let store = shown.services.daemon.store
        let draggedID = try #require(store.tab(surface: s2)?.id)
        let keptID = try #require(store.tab(surface: s1)?.id)
        let destID = try #require(store.tab(surface: s3)?.id)

        let sourceStrip = sourcePane.view.stripView
        let destStrip = destPane.view.stripView
        sourceStrip.syncFromModel()
        destStrip.syncFromModel()
        try #require(sourceStrip.presentedTabIDs.map(\.rawValue) == [keptID, draggedID])

        // Simulate an unrelated earlier snapshot starting before this drag commits.
        store.snapshotGeneration &+= 1
        let earlierGeneration = store.snapshotGeneration

        // 1. User drags `draggedID` out of `sourcePane`: source strip hides it via `detachedID`.
        sourceStrip.detachedID = StripTabID(draggedID)
        sourceStrip.sync(fromModel: false)
        try #require(sourceStrip.presentedTabIDs.map(\.rawValue) == [keptID])

        // Record `presentedTabIDs` at EVERY transition, including INSIDE `release:` (matching real
        // `TabDragSession.swift`: `sourcePane.syncStripFromStore()` then `detachedID = nil; sync(fromModel: false)`).
        var presentedSnapshots: [[String]] = [sourceStrip.presentedTabIDs.map(\.rawValue)]
        let lifecycle = TabDragLifecycle(
            restore: {
                sourceStrip.detachedID = nil
                sourceStrip.sync(fromModel: false)
                presentedSnapshots.append(sourceStrip.presentedTabIDs.map(\.rawValue))
            },
            release: {
                sourcePane.syncStripFromStore()
                sourceStrip.detachedID = nil
                sourceStrip.sync(fromModel: false)
                presentedSnapshots.append(sourceStrip.presentedTabIDs.map(\.rawValue))
            }
        )

        // 2. Drop commits to a new split (no optimistic pane move in store yet, just like `.newSplit`):
        let tx = try #require(lifecycle.beginCommit())
        store.whenApplied(tx) {
            lifecycle.settle(tx, ok: true)
            shown.content.applyCurrent()
            sourceStrip.syncFromModel()
            presentedSnapshots.append(sourceStrip.presentedTabIDs.map(\.rawValue))
        }

        // 3. Daemon sends `tab-changed(tx)` referencing the new split pane before `pane-added` (forcing `.resync`):
        let newPane = DaemonPaneID(rawValue: 3)
        let resyncEvent: DaemonEvent = .tabChanged(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1),
            screen: DaemonScreenID(rawValue: 1),
            pane: newPane,
            surface: s2,
            index: 0,
            entity: TabSnapshot(surface: s2, title: "Dragged"),
            clientTransactionID: tx
        ))
        let followup = store.apply(batch: [
            DaemonEventEnvelope(sequence: 10, event: resyncEvent),
        ])
        #expect(followup == .resync)
        shown.content.applyCurrent()
        sourcePane.syncStripFromStore()
        presentedSnapshots.append(sourceStrip.presentedTabIDs.map(\.rawValue))

        // 4. The earlier unrelated snapshot (covering seq 5 < 10) lands: must NOT settle `tx` or release `detachedID`.
        store.apply(snapshot: initialTree, diff: nil, covering: 5, startedGeneration: earlierGeneration)
        shown.content.applyCurrent()
        sourcePane.syncStripFromStore()
        presentedSnapshots.append(sourceStrip.presentedTabIDs.map(\.rawValue))

        #expect(
            !presentedSnapshots.contains { $0.contains(draggedID) },
            "dragged tab \(draggedID) transiently reappeared in source strip before covering snapshot: \(presentedSnapshots)"
        )
        #expect(lifecycle.phase == .committing(tx), "lifecycle must stay committing until the covering snapshot lands")

        // 5. Covering snapshot lands with `s2` in `newPane`: lifecycle settles via real `syncStripFromStore()`
        //    and `sourceStrip` NEVER re-shows `draggedID`.
        store.snapshotGeneration &+= 1
        let coveringGeneration = store.snapshotGeneration
        let finalLayout: LayoutNode = .split(
            id: DaemonSplitID(rawValue: 10),
            resourceID: ResourceID(rawValue: "s10"),
            direction: .right,
            ratio: 0.5,
            a: .leaf(p1),
            b: .split(id: DaemonSplitID(rawValue: 11), resourceID: ResourceID(rawValue: "s11"), direction: .right, ratio: 0.5, a: .leaf(p2), b: .leaf(newPane))
        )
        let finalTree = DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "drag", screens: [
                ScreenSnapshot(id: 1, active: true, activePane: newPane, layout: finalLayout, panes: [
                    PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1, title: "A")]),
                    PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s3, title: "B")]),
                    PaneSnapshot(id: newPane, tabs: [TabSnapshot(surface: s2, title: "Dragged")]),
                ]),
            ]),
        ])
        store.apply(snapshot: finalTree, diff: nil, covering: 10, startedGeneration: coveringGeneration)
        shown.content.applyCurrent()
        sourcePane.syncStripFromStore()
        presentedSnapshots.append(sourceStrip.presentedTabIDs.map(\.rawValue))

        #expect(lifecycle.phase == .settled)
        #expect(sourceStrip.detachedID == nil)
        #expect(sourceStrip.presentedTabIDs.map(\.rawValue) == [keptID])
        #expect(destStrip.presentedTabIDs.map(\.rawValue) == [destID])
        #expect(!presentedSnapshots.contains { $0.contains(draggedID) })
    }

    @Test func panePaintHoldSyncWhenFirstPaintedLeavesNoDanglingTimer() async {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let outgoing = NSView(frame: host.bounds)
        let incoming = SyncFirstPaintView(frame: host.bounds)
        host.addSubview(outgoing)
        host.addSubview(incoming)

        let clock = ManualClock()
        let hold = PanePaintHold(owner: "sync-test")
        hold.clock = clock

        var releaseCount = 0
        var endedCount = 0
        hold.begin(outgoing: outgoing, incoming: incoming, in: host, release: { _ in
            releaseCount += 1
        }, ended: {
            endedCount += 1
        })

        // Synchronous `whenFirstPainted` completed the hold immediately during `begin(...)`.
        #expect(hold.kept == nil)
        #expect(incoming.alphaValue == 1)
        #expect(releaseCount == 1)
        #expect(endedCount == 1)

        // Yield so any erroneously scheduled `DemandTimer` task would register on `clock`.
        for _ in 0..<25 { await Task.yield() }
        #expect(clock.sleeperCount == 0, "synchronous whenFirstPainted must not leave a dangling deadline timer")

        // Advancing past `limit` must NOT fire a stale deadline timer or double-invoke callbacks.
        clock.advance(by: .milliseconds(600))
        for _ in 0..<25 { await Task.yield() }
        #expect(releaseCount == 1)
        #expect(endedCount == 1)
    }
}
