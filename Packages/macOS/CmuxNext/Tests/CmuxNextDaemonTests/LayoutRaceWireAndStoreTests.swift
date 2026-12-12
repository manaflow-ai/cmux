import Foundation
import Testing
@testable import CmuxNextDaemon

/// Wire and store invariants for atomic split/close equalization, `layout_revision` fencing,
/// and instant cancellation wakeups (`CMUX-2278` / `CMUX-2281`).
@MainActor
struct LayoutRaceWireAndStoreTests {
    private static let workspaceKey = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000042")

    private static func twoPaneStore() -> (store: DaemonStore, p1: PaneID, p2: PaneID, split: SplitID) {
        let store = DaemonStore()
        let p1 = PaneID(rawValue: 10), p2 = PaneID(rawValue: 11)
        let s1 = SurfaceID(rawValue: 100), s2 = SurfaceID(rawValue: 101)
        let split = SplitID(rawValue: 20)
        let layout: LayoutNode = .split(id: split, resourceID: ResourceID(rawValue: "split_root"),
                                        direction: .right, ratio: 0.5, a: .leaf(p1), b: .leaf(p2))
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: p2, layout: layout,
                                    panes: [PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1)]),
                                            PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: s2)])])
        let ws = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: workspaceKey, name: "race", screens: [screen])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [ws]))
        return (store, p1, p2, split)
    }

    private static func splitRatios(in node: LayoutNode) -> [Double] {
        switch node {
        case .split(_, _, _, let ratio, let a, let b):
            [ratio] + splitRatios(in: a) + splitRatios(in: b)
        default:
            []
        }
    }

    @Test func provisionalEvenSplitEqualizesChainAndRollsBackAtomically() throws {
        let (store, _, p2, _) = Self.twoPaneStore()
        let prov3 = ProvisionalPane().sized(.even)
        let tx3 = ClientTransactionID.generate()
        store.intend(.splitPane(pane: p2, direction: .right, ratio: 0.5, provisional: prov3), transaction: tx3)

        let screenAfter3 = try #require(store.workspace(id: Self.workspaceKey.rawValue)?.screens.first)
        // Root splits 1 leaf on left vs 2 leaves on right => ratio = 1/3; inner split is 1 vs 1 => 0.5.
        let ratios3 = Self.splitRatios(in: screenAfter3.layout)
        #expect(ratios3.count == 2)
        #expect(abs(ratios3[0] - (1.0 / 3.0)) < 1e-6)
        #expect(abs(ratios3[1] - 0.5) < 1e-6)

        // Splitting a 4th pane along the same chain equalizes to [1/4, 1/3, 1/2] => equal quarters.
        let prov4 = ProvisionalPane().sized(.even)
        let tx4 = ClientTransactionID.generate()
        store.intend(.splitPane(pane: prov3.handle, direction: .right, ratio: 0.5, provisional: prov4), transaction: tx4)
        let screenAfter4 = try #require(store.workspace(id: Self.workspaceKey.rawValue)?.screens.first)
        let ratios4 = Self.splitRatios(in: screenAfter4.layout)
        #expect(ratios4.count == 3)
        #expect(abs(ratios4[0] - 0.25) < 1e-6)
        #expect(abs(ratios4[1] - (1.0 / 3.0)) < 1e-6)
        #expect(abs(ratios4[2] - 0.5) < 1e-6)

        // Rejecting both rolls back cleanly to the exact 0.5 two-pane tree with zero mirror violations.
        store.rejectIntent(tx4)
        store.rejectIntent(tx3)
        let rolledBack = try #require(store.workspace(id: Self.workspaceKey.rawValue)?.screens.first)
        #expect(Self.splitRatios(in: rolledBack.layout) == [0.5])
        #expect(rolledBack.panes.count == 2)
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func requestWithExtrasEncodesAdditiveWireFields() throws {
        let encoder = WireCoding.encoder()

        let fencedRatio = RequestWithExtras(
            base: SetSplitRatioRequest(split: SplitID(rawValue: 7), ratio: 0.4, transaction: 12),
            expectedLayoutRevision: 99
        )
        let ratioJSON = try #require(try JSONSerialization.jsonObject(with: encoder.encode(fencedRatio)) as? [String: Any])
        #expect(ratioJSON["split"] as? Int == 7)
        #expect(ratioJSON["expected_layout_revision"] as? Int == 99)
        #expect(ratioJSON["sizing"] == nil)
        #expect(ratioJSON["close_sizing"] == nil)

        let atomicClose = RequestWithExtras(
            base: CloseTabRequest(surface: SurfaceID(rawValue: 55)),
            closeSizing: CloseSizingPolicy(even: true, fitColumns: false)
        )
        let closeJSON = try #require(try JSONSerialization.jsonObject(with: encoder.encode(atomicClose)) as? [String: Any])
        #expect(closeJSON["surface"] as? Int == 55)
        let closeSizing = try #require(closeJSON["close_sizing"] as? [String: Any])
        #expect(closeSizing["even"] as? Bool == true)
        #expect(closeSizing["fit_columns"] as? Bool == false)

        let atomicMove = RequestWithExtras(
            base: MoveTabToSplitRequest(surface: SurfaceID(rawValue: 1), pane: PaneID(rawValue: 2), edge: .right, ratio: nil, transaction: nil),
            sizing: .even
        )
        let moveJSON = try #require(try JSONSerialization.jsonObject(with: encoder.encode(atomicMove)) as? [String: Any])
        #expect(moveJSON["sizing"] as? String == "even")
    }

    @Test func daemonTreeAndLayoutDeltaDecodeLayoutRevision() throws {
        let treeJSON = """
        {
          "workspace_revision": 1,
          "workspaces": [{
            "id": 1,
            "key": "00000000-0000-4000-8000-000000000042",
            "name": "rev",
            "screens": [{
              "id": 2,
              "active": true,
              "active_pane": 10,
              "layout_revision": 42,
              "layout": {"type": "leaf", "pane": 10},
              "panes": [{
                "id": 10,
                "tabs": [{"surface": 100, "title": "sh"}]
              }]
            }]
          }]
        }
        """
        let tree = try WireCoding.decoder().decode(DaemonTree.self, from: Data(treeJSON.utf8))
        let store = DaemonStore()
        store.apply(snapshot: tree)
        let screen = try #require(store.workspace(id: Self.workspaceKey.rawValue)?.screens.first)
        #expect(screen.layoutRevision == 42)

        let deltaJSON = """
        {
          "event": "layout-changed",
          "screen": 2,
          "active_pane": 10,
          "layout_revision": 43,
          "layout": {"type": "leaf", "pane": 10}
        }
        """
        let event = DaemonEvent.decode(name: "layout-changed", line: Data(deltaJSON.utf8))
        guard case .layoutChanged(let screenID, let delta?, _) = event else {
            Issue.record("expected layoutChanged event, got \(event)")
            return
        }
        #expect(screenID == ScreenID(rawValue: 2))
        #expect(delta.layoutRevision == 43)
        let followup = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: event)])
        #expect(followup == .none)
        #expect(screen.layoutRevision == 43)
    }

    @Test func screenRevisionsDecodeIndependentlyForOlderAndMixedPayloads() throws {
        let treeJSON = """
        {
          "workspaces": [{
            "id": 1,
            "key": "00000000-0000-4000-8000-000000000042",
            "name": "revisions",
            "screens": [
              {"id": 2, "layout_revision": 42},
              {"id": 3},
              {"id": 4, "layout_revision": "unrecognized"},
              {"id": 5, "layout_revision": 99}
            ]
          }]
        }
        """
        let tree = try WireCoding.decoder().decode(DaemonTree.self, from: Data(treeJSON.utf8))
        #expect(tree.workspaces.first?.screens.map(\.layoutRevision) == [42, nil, nil, 99])
    }

    @Test func daemonErrorClassifiesStaleLayoutAndRowRevisions() {
        let staleLayout = DaemonError.command(cmd: "set-split-ratio", message: "stale", code: DaemonError.staleLayoutRevisionCode)
        let staleRow = DaemonError.command(cmd: "set-row-heights", message: "stale", code: DaemonError.rowSetStaleCode)
        let other = DaemonError.command(cmd: "set-split-ratio", message: "missing", code: "pane-not-found")

        #expect(staleLayout.isStaleLayoutRevision)
        #expect(staleLayout.isStaleRowLayout)
        #expect(!staleRow.isStaleLayoutRevision)
        #expect(staleRow.isStaleRowLayout)
        #expect(!other.isStaleLayoutRevision)
        #expect(!other.isStaleRowLayout)
        #expect(!DaemonError.notConnected.isStaleLayoutRevision)
    }

    @Test func cancellingCreationBumpsTabListRevisionImmediately() {
        let (store, _, p2, _) = Self.twoPaneStore()
        let prov = ProvisionalPane().sized(.even)
        let tx = ClientTransactionID.generate()
        store.intend(.splitPane(pane: p2, direction: .right, ratio: 0.5, provisional: prov), transaction: tx)

        let revBefore = store.tabListRevision
        #expect(store.creations.cancel(pane: prov.handle))
        #expect(store.creations.wasCancelled(tx))
        #expect(store.tabListRevision != revBefore)
    }

    @Test func provisionalEvenSplitRespectsPerpendicularBoundary() throws {
        // Build [(p1 | p2) / p3] | p4 with outer ratio 0.7/0.3 and vertical ratio 0.5/0.5.
        let store = DaemonStore()
        let p1 = PaneID(rawValue: 10), p2 = PaneID(rawValue: 11), p3 = PaneID(rawValue: 12), p4 = PaneID(rawValue: 13)
        let innerH: LayoutNode = .split(id: SplitID(rawValue: 22), resourceID: ResourceID(rawValue: "s_inner_h"),
                                        direction: .right, ratio: 0.5, a: .leaf(p1), b: .leaf(p2))
        let innerV: LayoutNode = .split(id: SplitID(rawValue: 21), resourceID: ResourceID(rawValue: "s_inner_v"),
                                        direction: .down, ratio: 0.5, a: innerH, b: .leaf(p3))
        let outerH: LayoutNode = .split(id: SplitID(rawValue: 20), resourceID: ResourceID(rawValue: "s_outer_h"),
                                        direction: .right, ratio: 0.7, a: innerV, b: .leaf(p4))
        let panes = [p1, p2, p3, p4].enumerated().map { idx, pane in
            PaneSnapshot(id: pane, tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(100 + idx)))])
        }
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: p2, layout: outerH, panes: panes)
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: Self.workspaceKey, name: "perp", screens: [screen]),
        ]))

        let prov5 = ProvisionalPane().sized(.even)
        let tx = ClientTransactionID.generate()
        store.intend(.splitPane(pane: p2, direction: .right, ratio: 0.5, provisional: prov5), transaction: tx)

        let updated = try #require(store.workspace(id: Self.workspaceKey.rawValue)?.screens.first?.layout)
        guard case .split(_, _, .right, let outerRatio, let leftBranch, .leaf(let rightLeaf)) = updated else {
            Issue.record("expected outer horizontal split, got \(updated)")
            return
        }
        #expect(rightLeaf == p4)
        #expect(abs(outerRatio - 0.7) < 1e-6, "outer split across perpendicular boundary must stay 0.7, got \(outerRatio)")

        guard case .split(_, _, .down, let vertRatio, let topBranch, .leaf(let bottomLeaf)) = leftBranch else {
            Issue.record("expected vertical split on left branch, got \(leftBranch)")
            return
        }
        #expect(bottomLeaf == p3)
        #expect(abs(vertRatio - 0.5) < 1e-6, "perpendicular vertical split must stay 0.5, got \(vertRatio)")

        let innerRatios = Self.splitRatios(in: topBranch)
        #expect(innerRatios.count == 2)
        #expect(abs(innerRatios[0] - (1.0 / 3.0)) < 1e-6, "inner chain must equalize to 1/3, got \(innerRatios)")
        #expect(abs(innerRatios[1] - 0.5) < 1e-6)
    }
}
