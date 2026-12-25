#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A Mac's tree with a workspace more or less, in the Metal list at 5000 rows: its whole model splices that row in or
/// out and models only the rows it changes, instead of looking at every row (`ws.model` 95 ms over the list bench's 40
/// inserts and removes at n5000 against the UIKit list's 14, 2026-12-24), and is the model a whole build makes.
@MainActor
@Suite(.serialized) struct WorkspacesMetalSpliceModelTests {
    typealias Fold = WorkspacesMetalFoldModelTests
    static let macID = Fold.macID

    /// A workspace the Mac adds first in its order and then closes, at n5000 (the list bench's insert-remove): no
    /// whole model, the new row and the ends of the run it joins or leaves modelled (`w10`, whose Move Up comes or
    /// goes, and the last loose row `w4999`), every other item kept, and the model a whole build makes.
    @Test func anInsertAndARemoveAtN5000ModelOnlyTheRowsTheyChange() throws {
        try Fold.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            let base = Fold.rows(5_000, now: now)
            store.workspaces = base
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Fold.Host(store: store, creator: creator)
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            _ = probe.takeCounts()
            #expect(store.notesRowSplices, "the Metal list does not ask the store for rows that come and go")
            var added = Workspace(id: "w-new", macID: Self.macID, title: "new agent", directory: "~/src/new", tabs: [],
                                  lastActivityAt: now)
            added.sidebarIndex = -1
            for rows in [[added] + base, base] {
                let before = try #require(host.model)
                store.replaceWorkspaces(macID: Self.macID, with: rows)
                for _ in 0..<3 { Fold.Host.settle() }
                let counts = probe.takeCounts()
                let after = try #require(host.model)
                #expect((counts["ws.model.whole"] ?? 0) == 0, "a row that came or went built the whole model: \(counts)")
                #expect((counts["ws.model.splice"] ?? 0) == 1, "the model did not splice the row: \(counts)")
                #expect((counts["ws.model.rowsRead"] ?? 0) <= 3, "rows modelled: \(counts)")
                let ends: Set<String> = ["ws.w-new", "ws.w10", "ws.w4999"]
                var kept = 0
                for (key, item) in before.items where key.hasPrefix("ws.") && !ends.contains(key) {
                    #expect(after.items[key] == item)
                    kept += 1
                }
                #expect(kept > 4_900)
                #expect((after.items["ws.w-new"] != nil) == (rows.count > base.count))
                #expect(after.patchedItems.count <= 3, "items drawn again: \(after.patchedItems)")
                // The rows it wrote copied their tables alone, never the 5000 rows' (counted, `WorkspacesListItems`).
                let copied = counts["ws.model.itemsCopied"] ?? 0
                #expect(copied <= 6 * after.items.largestTable, "items copied: \(copied)")
                #expect(copied < 100, "items copied: \(copied)")
                let whole = try #require(Fold.wholeModel(store, creator))
                #expect(Fold.sameList(after, whole), "the model differs from a whole build (\(rows.count) rows)")
                _ = probe.takeCounts()
            }
        }
    }

    /// The store's splice of a Mac's tree with a row more and a row changed (`RowSplice`): rows that are the same bytes
    /// are equal without `==`, and a row changed in place (its title, its branch) is still found changed.
    @Test func aSpliceFindsTheRowsChangedBesideTheOneThatCame() throws {
        let now = Date()
        let store = AppStore.mock(now: now)
        let base = Fold.rows(2_000, now: now)
        store.workspaces = base
        store.notesRowSplices = true
        var added = Workspace(id: "w-new", macID: Self.macID, title: "new agent", directory: "~/src/new", tabs: [],
                              lastActivityAt: now)
        added.sidebarIndex = -1
        var rows = [added] + base
        rows[700].title = "renamed"
        rows[1500].branch = "other"
        let revision = store.workspacesRevision
        store.replaceWorkspaces(macID: Self.macID, with: rows)
        let splice = try #require(store.rowSplice(since: revision))
        #expect(splice.inserted == ["w-new"])
        #expect(splice.removed.isEmpty)
        #expect(splice.changed == [rows[700].id, rows[1500].id])
        // The same tree again, a row taken out: no row changed.
        let again = store.workspacesRevision
        store.replaceWorkspaces(macID: Self.macID, with: Array(rows.dropFirst()))
        let back = try #require(store.rowSplice(since: again))
        #expect(back.removed == ["w-new"])
        #expect(back.changed.isEmpty)
    }

    /// Rows the Mac adds and closes anywhere in its order (loose, into a group's run, into a folded group, needing
    /// you, several at once), among rows changing in place, folds and renumbered rows: after each the Metal list's
    /// model is the one a whole build makes, and most of them are splices.
    @Test func splicesAmongOtherChangesAreTheWholeBuild() throws {
        try Fold.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            store.workspaces = Fold.rows(400, now: now, spacing: 10)
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Fold.Host(store: store, creator: creator)
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            _ = probe.takeCounts()
            var state: UInt64 = 7
            func next(_ bound: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((state >> 33) % UInt64(bound))
            }
            var made = 0
            var splices = 0
            for round in 0..<48 {
                var rows = store.workspaces.filter { $0.macID == Self.macID }.sorted { ($0.sidebarIndex ?? 0) < ($1.sidebarIndex ?? 0) }
                switch next(8) {
                case 0, 1, 2:
                    // One to three new rows, each beside a random row: loose, or in that row's group.
                    for _ in 0...next(3) {
                        let beside = rows[next(rows.count)]
                        var ws = Workspace(id: "n\(made)", macID: Self.macID, title: "new \(made)", directory: "~/src/n",
                                           tabs: [], lastActivityAt: now.addingTimeInterval(Double(made)))
                        made += 1
                        ws.sidebarIndex = (beside.sidebarIndex ?? 0) + 1 + next(8)
                        if next(2) == 0 { ws.group = beside.group }
                        if next(6) == 0 { ws.needsAttention = true }
                        rows.append(ws)
                    }
                case 3, 4:
                    // One or two rows closed.
                    for _ in 0...next(2) where rows.count > 50 { rows.remove(at: next(rows.count)) }
                case 5:
                    // A row closed and another changed in place.
                    rows.remove(at: next(rows.count))
                    let at = next(rows.count)
                    rows[at].title = "agent r\(round)"
                case 6:
                    // A fold: an update, not a splice.
                    if let group = rows.first(where: { $0.group != nil && next(4) == 0 })?.group {
                        creator.setGroupCollapsed(group, on: Self.macID, !group.isCollapsed)
                    }
                    rows = store.workspaces.filter { $0.macID == Self.macID }
                default:
                    // Every row renumbered (the Mac's own order written out again) and one more row: a whole build.
                    for index in rows.indices { rows[index].sidebarIndex = (rows[index].sidebarIndex ?? 0) + 1 }
                    var ws = Workspace(id: "n\(made)", macID: Self.macID, title: "new \(made)", directory: "~/src/n",
                                       tabs: [], lastActivityAt: now)
                    made += 1
                    ws.sidebarIndex = -5
                    rows.append(ws)
                }
                rows.sort { ($0.sidebarIndex ?? 0) < ($1.sidebarIndex ?? 0) }
                store.replaceWorkspaces(macID: Self.macID, with: rows)
                for _ in 0..<2 { Fold.Host.settle() }
                splices += probe.takeCounts()["ws.model.splice"] ?? 0
                let after = try #require(host.model)
                let whole = try #require(Fold.wholeModel(store, creator))
                #expect(Fold.sameList(after, whole), "round \(round): the model differs from a whole build")
                if !Fold.sameList(after, whole) { return }
                _ = probe.takeCounts()
            }
            #expect(splices >= 12, "splices: \(splices)")
        }
    }

    /// The store notes rows that came and went only for a reader that asks, as one splice since the revision before.
    @Test func theStoreNotesASpliceOnlyWhenAsked() {
        let now = Date()
        let store = AppStore.mock(now: now)
        let base = Fold.rows(300, now: now, spacing: 10)
        store.workspaces = base
        var added = Workspace(id: "w-new", macID: Self.macID, title: "new", directory: "~", tabs: [], lastActivityAt: now)
        added.sidebarIndex = 15
        var rows = base
        rows.insert(added, at: 2)
        store.replaceWorkspaces(macID: Self.macID, with: rows)
        #expect(store.rowSplice(since: store.workspacesRevision - 1) == nil, "a splice was noted with no reader")
        store.notesRowSplices = true
        store.replaceWorkspaces(macID: Self.macID, with: base)
        var splice = store.rowSplice(since: store.workspacesRevision - 1)
        #expect(splice?.removed == ["w-new"] && splice?.inserted.isEmpty == true && splice?.changed.isEmpty == true)
        var changed = rows
        changed[10].title = "renamed"
        changed.remove(at: 200)
        store.replaceWorkspaces(macID: Self.macID, with: changed)
        splice = store.rowSplice(since: store.workspacesRevision - 1)
        #expect(splice?.inserted == ["w-new"] && splice?.removed == [base[199].id] && splice?.changed == [base[9].id])
        #expect(store.rowSplice(since: store.workspacesRevision - 2) == nil, "a splice read across two changes")
        // A row that moved is no splice.
        var moved = changed
        moved.swapAt(3, 40)
        store.replaceWorkspaces(macID: Self.macID, with: moved)
        #expect(store.rowSplice(since: store.workspacesRevision - 1) == nil)
    }

    /// The UIKit list asks the store for no splice and builds its model as it did.
    @Test func theUIKitListAsksNoSplice() throws {
        let key = "devswitch.workspaces.metal"
        let was = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set("off", forKey: key)
        defer {
            if let was { UserDefaults.standard.set(was, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let now = Date()
        let store = AppStore.mock(now: now)
        let base = Fold.rows(500, now: now)
        store.workspaces = base
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let host = Fold.Host(store: store, creator: creator)
        let probe = ListApplyProbe.shared
        probe.counting = true
        defer {
            host.close()
            probe.counting = false
            _ = probe.takeCounts()
        }
        _ = probe.takeCounts()
        #expect(!store.notesRowSplices)
        var added = Workspace(id: "w-new", macID: Self.macID, title: "new", directory: "~", tabs: [], lastActivityAt: now)
        added.sidebarIndex = -1
        store.replaceWorkspaces(macID: Self.macID, with: [added] + base)
        for _ in 0..<3 { Fold.Host.settle() }
        let counts = probe.takeCounts()
        #expect((counts["ws.model.splice"] ?? 0) == 0 && (counts["ws.model.whole"] ?? 0) >= 1, "\(counts)")
    }
}
#endif
