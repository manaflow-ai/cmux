#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A fold or a splice in the Metal list at 5000 rows reaches the engine as an edit (`WorkspacesMetalSnapshotBuilder.edit`,
/// `ListLayoutEngine.apply(_ edit:)`): the snapshot makes and the engine writes and indexes only the rows that came,
/// went or changed. The whole snapshot looked at all 5000 rows for a fold of 10 (0.9 ms of `ws.metal.snap`), and its
/// apply flattened, indexed and measured them (1.2 ms of `ws.metal.apply`, list bench, n5000 collapse).
@MainActor
@Suite(.serialized) struct WorkspacesMetalEditTests {
    typealias Fold = WorkspacesMetalFoldModelTests
    static let macID = Fold.macID

    static func controller() -> WorkspacesMetalController? {
        (ListBenchSurfaces.surface("workspaces", renderer: "metal") as? WorkspacesMetalBenchSurface)?.mountedController
    }

    /// The rows the engine shows are the model's, and each converted row is the one a whole snapshot makes of it (a row
    /// held `pending` away from the screen is compared by id: the whole snapshot may convert it a frame early).
    static func expectWhole(_ controller: WorkspacesMetalController, _ step: String) {
        guard let engine = controller.list?.engine else {
            Issue.record("\(step): no list")
            return
        }
        let shown = engine.snapshot.sections
        #expect(shown.map(\.id) == controller.shownSections.map(\.id), "\(step): sections")
        #expect(shown.map { $0.rows.map(\.id) } == controller.shownSections.map(\.items), "\(step): rows")
        #expect(engine.items.map(\.row.id) == controller.shownSections.flatMap(\.items), "\(step): the engine's rows")
        // A builder of its own: the list's keeps its state.
        let fresh = WorkspacesMetalSnapshotBuilder()
        fresh.hostedHeights = controller.snapshots.hostedHeights
        let whole = fresh.snapshot(controller.shownSections, items: controller.items, now: SurfaceMinuteClock.workspaces.now)
        func pending(_ row: ListRow) -> Bool {
            if case .pending? = row.content(as: WorkspacesMetalContent.self)?.body { return true }
            return false
        }
        var differ: [String] = []
        for (a, b) in zip(shown.flatMap(\.rows), whole.sections.flatMap(\.rows)) where !pending(a) {
            if a.id != b.id || a.contentHash != b.contentHash || a.isDraggable != b.isDraggable || a.acceptsInto != b.acceptsInto {
                differ.append(a.id)
            }
        }
        #expect(differ.isEmpty, "\(step): rows not the whole snapshot's: \(differ.prefix(5))")
    }

    /// Collapse and Expand Workspace Group of a group of 10 at n5000, then a row the Mac adds and closes: each is one
    /// edit, no whole snapshot, and touches its rows alone (the fold: the 10 rows and the header; the splice: the row
    /// and the rows whose actions change).
    @Test func aFoldOfTenAndASpliceAtN5000TouchOnlyTheirRows() throws {
        try Fold.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            let base = Fold.rows(5_000, now: now)
            store.workspaces = base
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Fold.Host(store: store, creator: creator)
            let controller = try #require(Self.controller())
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            _ = probe.takeCounts()
            // g101: rows 2525 to 2534, none needing you: a run of 10 in Recent.
            let members = store.workspaces.filter { $0.group?.id == "g101" }.map(\.id)
            #expect(members.count == 10)
            for collapsed in [true, false] {
                let group = try #require(store.workspace(id: "w2525")?.group)
                creator.setGroupCollapsed(group, on: Self.macID, collapsed)
                for _ in 0..<3 { Fold.Host.settle() }
                let counts = probe.takeCounts()
                print("WorkspacesMetalEditTests n5000 fold (collapsed \(collapsed)): \(counts.filter { $0.key.hasPrefix("ws.metal.") })")
                let edits = counts["ws.metal.edit"] ?? 0
                #expect(edits >= 1, "the fold was not an edit: \(counts)")
                #expect((counts["ws.metal.moved"] ?? 0) + (counts["ws.metal.whole"] ?? 0) == 0, "a whole snapshot: \(counts)")
                #expect((counts["ws.metal.rowsSnapshotted"] ?? 0) <= 12 * edits, "rows snapshotted: \(counts)")
                #expect((counts["ws.metal.rowsApplied"] ?? 0) <= 11 * edits, "rows applied: \(counts)")
                #expect((counts["ws.metal.rowsIndexed"] ?? 0) <= 10 * edits, "rows indexed: \(counts)")
                let shown = controller.list?.engine.items.contains { $0.row.id == "ws.w2526" } ?? false
                #expect(shown == !collapsed)
                Self.expectWhole(controller, "fold (collapsed \(collapsed))")
            }
            // What the same list cost shown whole (as every fold and splice was before the edit path).
            controller.show(animated: false)
            let whole = probe.takeCounts()
            print("WorkspacesMetalEditTests n5000 whole show: \(whole.filter { $0.key.hasPrefix("ws.metal.") })")
            #expect((whole["ws.metal.rowsSnapshotted"] ?? 0) > 4_000, "a whole snapshot: \(whole)")
            #expect((whole["ws.metal.rowsApplied"] ?? 0) > 4_000 && (whole["ws.metal.rowsIndexed"] ?? 0) > 4_000, "a whole apply: \(whole)")
            var added = Workspace(id: "w-new", macID: Self.macID, title: "new agent", directory: "~/src/new", tabs: [],
                                  lastActivityAt: now)
            added.sidebarIndex = -1
            for rows in [[added] + base, base] {
                store.replaceWorkspaces(macID: Self.macID, with: rows)
                for _ in 0..<3 { Fold.Host.settle() }
                let counts = probe.takeCounts()
                print("WorkspacesMetalEditTests n5000 splice (\(rows.count) rows): \(counts.filter { $0.key.hasPrefix("ws.metal.") })")
                let edits = counts["ws.metal.edit"] ?? 0
                #expect(edits >= 1, "the splice was not an edit: \(counts)")
                #expect((counts["ws.metal.moved"] ?? 0) + (counts["ws.metal.whole"] ?? 0) == 0, "a whole snapshot: \(counts)")
                #expect((counts["ws.metal.rowsSnapshotted"] ?? 0) <= 4 * edits, "rows snapshotted: \(counts)")
                #expect((counts["ws.metal.rowsApplied"] ?? 0) <= 3 * edits, "rows applied: \(counts)")
                #expect((counts["ws.metal.rowsIndexed"] ?? 0) <= 1 * edits, "rows indexed: \(counts)")
                Self.expectWhole(controller, "splice (\(rows.count) rows)")
            }
        }
    }

    /// Random folds, rows coming and going, and rows changing in place, at 400 rows, the list scrolled at times: after
    /// each the engine shows the model's rows as a whole snapshot makes them, and most changes are edits.
    @Test func foldsAndSplicesAsEditsShowTheWholeSnapshot() throws {
        try Fold.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            store.workspaces = Fold.rows(400, now: now, spacing: 10)
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Fold.Host(store: store, creator: creator)
            let controller = try #require(Self.controller())
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            _ = probe.takeCounts()
            var state: UInt64 = 23
            func next(_ bound: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((state >> 33) % UInt64(bound))
            }
            var made = 0
            for round in 0..<36 {
                var rows = store.workspaces.filter { $0.macID == Self.macID }.sorted { ($0.sidebarIndex ?? 0) < ($1.sidebarIndex ?? 0) }
                switch next(6) {
                case 0, 1:
                    if let group = store.workspace(id: "w\(next(16) * 25)")?.group {
                        creator.setGroupCollapsed(group, on: Self.macID, !group.isCollapsed)
                    }
                case 2:
                    let beside = rows[next(rows.count)]
                    var ws = Workspace(id: "n\(made)", macID: Self.macID, title: "new \(made)", directory: "~/src/n",
                                       tabs: [], lastActivityAt: now.addingTimeInterval(Double(made)))
                    made += 1
                    ws.sidebarIndex = (beside.sidebarIndex ?? 0) + 1 + next(8)
                    if next(2) == 0 { ws.group = beside.group }
                    rows.append(ws)
                    store.replaceWorkspaces(macID: Self.macID, with: rows)
                case 3:
                    rows.remove(at: next(rows.count))
                    store.replaceWorkspaces(macID: Self.macID, with: rows)
                case 4:
                    var changed = rows[next(rows.count)]
                    changed.title = "agent r\(round)"
                    store.updateWorkspaces(macID: Self.macID, rows: [changed])
                default:
                    if let engine = controller.list?.engine {
                        engine.setOffset(Double(next(max(1, Int(engine.contentHeight) - 600))))
                    }
                }
                for _ in 0..<2 { Fold.Host.settle() }
                Self.expectWhole(controller, "round \(round)")
            }
            let counts = probe.takeCounts()
            #expect((counts["ws.metal.edit"] ?? 0) >= 6, "edits: \(counts)")
        }
    }
}
#endif
