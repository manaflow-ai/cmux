#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Collapse / Expand Workspace Group in the Metal list at 5000 rows: its whole model hides or shows the folded run's
/// rows and nothing else, and is the model a whole build makes. A fold built the whole model, 5000 rows looked at
/// each time: `ws.model` 59 ms over the list bench's 14 folds against the UIKit list's 9 (n5000, 2026-12-24).
@MainActor
@Suite(.serialized) struct WorkspacesMetalFoldModelTests {
    static let macID = "mac-studio"

    /// `count` rows of the Mac Studio in its sidebar order: every 25 rows a group of 10 (`g0`, `g1`, ...), one row
    /// of each fourth group needing you (in Needs You, its group's run is the other 9).
    static func rows(_ count: Int, now: Date) -> [Workspace] {
        (0..<count).map { index in
            var ws = Workspace(id: "w\(index)", macID: macID, title: "agent \(index)", directory: "~/src/p\(index % 7)",
                               tabs: [], lastActivityAt: now.addingTimeInterval(-Double(index)), focusOrder: index % 3)
            ws.sidebarIndex = index
            if index % 25 < 10 { ws.group = MacWorkspaceGroup(id: "g\(index / 25)", name: "group \(index / 25)", color: "green") }
            if index % 100 == 3 { ws.needsAttention = true }
            return ws
        }
    }

    /// The Workspaces list in a window, drawn by the Metal list, and the models it makes.
    @MainActor
    final class Host {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        private var list: ObjectIdentifier?

        init(store: AppStore, creator: WorkspaceCreator) {
            let known = Set(WorkspacesListModelProbe.models.keys)
            let page = NavigationStack { WorkspacesList(store: store, creator: creator, open: { _ in }) }
            window.rootViewController = UIHostingController(rootView: page)
            window.makeKeyAndVisible()
            for _ in 0..<5 { Self.settle() }
            list = WorkspacesListModelProbe.models.keys.first { !known.contains($0) }
        }

        /// The last model this list made.
        var model: WorkspacesListModel? { list.flatMap { WorkspacesListModelProbe.models[$0] } }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            if let list { WorkspacesListModelProbe.forget(list) }
            list = nil
        }

        static func settle() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
    }

    /// The model a fresh list builds whole from the store as it is now.
    static func wholeModel(_ store: AppStore, _ creator: WorkspaceCreator) -> WorkspacesListModel? {
        let host = Host(store: store, creator: creator)
        defer { host.close() }
        return host.model
    }

    /// Whether `a` and `b` show the same list: sections, items, and where the pages break.
    static func sameList(_ a: WorkspacesListModel, _ b: WorkspacesListModel) -> Bool {
        guard a.sections == b.sections, a.items.count == b.items.count, a.pageBreaks == b.pageBreaks,
              a.rowsHeld == b.rowsHeld, a.rowsAfter == b.rowsAfter, a.hasMore == b.hasMore else { return false }
        return a.items.allSatisfy { b.items[$0.key] == $0.value }
    }

    static func withMetalList(_ body: () throws -> Void) rethrows {
        let key = "devswitch.workspaces.metal"
        let was = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set("on", forKey: key)
        WorkspacesListModelProbe.keeps = true
        defer {
            if let was { UserDefaults.standard.set(was, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            WorkspacesListModelProbe.keeps = false
            WorkspacesListModelProbe.reset()
        }
        try body()
    }

    /// A fold of a group of 10 at n5000 models at most its rows (0 to collapse it but its Needs You row, 10 to open
    /// it), builds no whole model, keeps every other item as it was, and leaves the model a whole build makes.
    @Test func aFoldAtN5000ModelsOnlyTheFoldedRows() throws {
        try Self.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            store.workspaces = Self.rows(5_000, now: now)
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Host(store: store, creator: creator)
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            _ = probe.takeCounts()
            let members = store.workspaces.filter { $0.group?.id == "g100" }.map(\.id)
            #expect(members.count == 10)
            for collapsed in [true, false] {
                let before = try #require(host.model)
                let group = try #require(store.workspace(id: "w2500")?.group)
                creator.setGroupCollapsed(group, on: Self.macID, collapsed)
                for _ in 0..<3 { Host.settle() }
                let counts = probe.takeCounts()
                let after = try #require(host.model)
                #expect((counts["ws.model.whole"] ?? 0) == 0, "a fold built the whole model: \(counts)")
                #expect((counts["ws.model.fold"] ?? 0) == 1, "the model did not fold the run: \(counts)")
                // Collapsed: the Needs You row of the group is made again (its group's fold). Opened: the run's 9 too.
                #expect((counts["ws.model.rowsRead"] ?? 0) == (collapsed ? 1 : members.count), "rows modelled: \(counts)")
                let header = after.items["group.group-\(Self.macID)-g100-0"]
                guard case let .group(model)? = header else {
                    Issue.record("no header for g100: \(String(describing: header))")
                    return
                }
                #expect(model.group.isCollapsed == collapsed)
                // Every row not in the group is the last model's own item.
                var kept = 0
                for (key, item) in before.items where key.hasPrefix("ws.") && !members.contains(String(key.dropFirst(3))) {
                    #expect(after.items[key] == item)
                    kept += 1
                }
                #expect(kept > 4_900)
                #expect(after.patchedItems.count <= members.count + 1, "items drawn again: \(after.patchedItems.count)")
                let whole = try #require(Self.wholeModel(store, creator))
                #expect(Self.sameList(after, whole), "the folded model differs from a whole build (collapsed: \(collapsed))")
                _ = probe.takeCounts()
            }
        }
    }

    /// Random folds and opens, among rows changing in place, on the Metal list: after each the model is the one a
    /// whole build makes, and no fold built it whole.
    @Test func foldsAmongRowChangesAreTheWholeBuild() throws {
        try Self.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            store.workspaces = Self.rows(600, now: now)
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Host(store: store, creator: creator)
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            var state: UInt64 = 41
            func next(_ bound: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((state >> 33) % UInt64(bound))
            }
            var folds = 0
            for round in 0..<24 {
                // One of the 24 groups (its first row is every 25th).
                if let group = store.workspace(id: "w\(next(24) * 25)")?.group {
                    creator.setGroupCollapsed(group, on: Self.macID, !group.isCollapsed)
                    folds += 1
                }
                if next(2) == 0 {
                    var changed = store.workspaces[next(store.workspaces.count)]
                    changed.title = "agent r\(round)"
                    store.updateWorkspaces(macID: Self.macID, rows: [changed])
                }
                for _ in 0..<2 { Host.settle() }
                let after = try #require(host.model)
                let whole = try #require(Self.wholeModel(store, creator))
                #expect(Self.sameList(after, whole), "round \(round): the model differs from a whole build")
            }
            let counts = probe.takeCounts()
            #expect(folds == 24, "folds: \(folds)")
            #expect((counts["ws.model.fold"] ?? 0) >= folds, "folds the model did not fold: \(counts)")
        }
    }

    /// A group whose every member needs you has no run in Recent: a fold of it builds the model whole (its header, if
    /// any, is an empty group's), and the model is the one a whole build makes.
    @Test func aFoldOfAGroupWithNoRunInRecentBuildsWhole() throws {
        try Self.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            store.workspaces = Self.rows(400, now: now).map { row in
                var row = row
                if row.group?.id == "g7" { row.needsAttention = true }
                return row
            }
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Host(store: store, creator: creator)
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            _ = probe.takeCounts()
            for collapsed in [true, false] {
                let group = try #require(store.workspace(id: "w175")?.group)
                creator.setGroupCollapsed(group, on: Self.macID, collapsed)
                for _ in 0..<3 { Host.settle() }
                let counts = probe.takeCounts()
                #expect((counts["ws.model.fold"] ?? 0) == 0, "a group with no run in Recent was folded in place: \(counts)")
                let after = try #require(host.model)
                let whole = try #require(Self.wholeModel(store, creator))
                #expect(Self.sameList(after, whole), "the model differs from a whole build (collapsed: \(collapsed))")
                _ = probe.takeCounts()
            }
        }
    }

    /// A workspace the Mac adds first in its order and then closes, at n5000 (the list bench's insert-remove): the
    /// Metal list's model makes the new row and the ends of the run it joins or leaves, no other, keeps every other
    /// row's item, and is the model a whole build makes each time.
    @Test func anInsertAndARemoveAtN5000ModelOnlyTheRowsTheyChange() throws {
        try Self.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            let base = Self.rows(5_000, now: now)
            store.workspaces = base
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Host(store: store, creator: creator)
            let probe = ListApplyProbe.shared
            probe.counting = true
            defer {
                host.close()
                probe.counting = false
                _ = probe.takeCounts()
            }
            _ = probe.takeCounts()
            var added = Workspace(id: "w-new", macID: Self.macID, title: "new agent", directory: "~/src/new", tabs: [],
                                  lastActivityAt: now)
            added.sidebarIndex = -1
            for rows in [[added] + base, base] {
                let before = try #require(host.model)
                store.replaceWorkspaces(macID: Self.macID, with: rows)
                for _ in 0..<3 { Host.settle() }
                let counts = probe.takeCounts()
                let after = try #require(host.model)
                // The new row, and the ends of the loose rows' Move Up / Down run, before and after (`w10`, whose Move
                // Up comes or goes, and the last loose row, `w4999`).
                let ends: Set<String> = ["ws.w-new", "ws.w10", "ws.w4999"]
                #expect((counts["ws.model.rowsMade"] ?? 0) <= 3, "rows modelled: \(counts)")
                var kept = 0
                for (key, item) in before.items where key.hasPrefix("ws.") && !ends.contains(key) {
                    #expect(after.items[key] == item)
                    kept += 1
                }
                #expect(kept > 4_900)
                #expect((after.items["ws.w-new"] != nil) == (rows.count > base.count))
                let whole = try #require(Self.wholeModel(store, creator))
                #expect(Self.sameList(after, whole), "the model differs from a whole build (\(rows.count) rows)")
                _ = probe.takeCounts()
            }
        }
    }
}
#endif
