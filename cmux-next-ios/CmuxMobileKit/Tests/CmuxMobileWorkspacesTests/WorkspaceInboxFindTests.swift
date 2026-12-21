import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// An update of the Workspaces inbox finds each row a Mac changed where the list's order puts it,
/// not by a walk of every list. Each update walked every listed row (and `recent` again in its
/// sections) to write 8 changed rows: 1.4 ms a publication at 5,000 rows on the simulator, 3.9 ms
/// on an iPhone 16 Plus (list bench, 2026-12-20). What the list shows is the inbox a whole build makes.
@MainActor
@Suite struct WorkspaceInboxFindTests {
    typealias Patch = WorkspaceInboxPatchTests

    /// One Mac in its own order, as the bench's fixture and a long real list are: a group every
    /// 10 rows of 4 members, a pin every 250 rows, an agent waiting every 50.
    static func macOrdered(_ count: Int, macs: [String] = ["m1"]) -> [Workspace] {
        var rows = Patch.rows(count, macOrder: true, macs: macs)
        for index in rows.indices {
            let place = rows[index].sidebarIndex ?? index
            if place % 10 < 4 { rows[index].group = MacWorkspaceGroup(id: "g\(place / 10)", name: "group \(place / 10)", color: "green") }
            if index % 250 == 7 { rows[index].isPinned = true; rows[index].pinIndex = index }
            if index % 50 == 3 { rows[index].needsAttention = true }
        }
        return rows
    }

    /// 40 rows changed in place at once, in every list (Needs You, Pinned, Recent and its group
    /// runs): the update reads a few rows per changed row, and is the inbox a whole build makes.
    @Test(arguments: [true, false]) func changedRowsAreFoundWithoutAWalk(_ macOrder: Bool) {
        var rows = Self.macOrdered(5_000)
        if !macOrder { for index in rows.indices { rows[index].sidebarIndex = nil; rows[index].group = nil } }
        let store = Patch.store(rows)
        let memo = WorkspaceInbox.Memo()
        let first = memo.inbox(Patch.input(store, memo))
        #expect(first.isMacOrder == macOrder)
        #expect(!first.needsYou.isEmpty && !first.pinned.isEmpty)
        let whole = memo.wholeBuilds, searched = memo.rowsSearched
        var changed: [Workspace] = []
        for index in stride(from: 3, to: 5_000, by: 125) {
            var row = store.workspaces[index]
            row.title = "agent \(index) (spinner)"
            changed.append(row)
        }
        store.updateWorkspaces(macID: "m1", rows: changed)
        let inbox = memo.inbox(Patch.input(store, memo))
        #expect(memo.wholeBuilds == whole, "rows changed in place built the whole inbox")
        #expect(memo.lastPatchedRows == Set(changed.map(\.id)))
        let read = memo.rowsSearched - searched
        // About 13 reads to find a row in 5,000, and a few more in its run: a walk is 5,000 alone.
        #expect(read < changed.count * 40, "rows read to find \(changed.count) changed rows: \(read)")
        #expect(inbox == WorkspaceInbox(scope: .all, macs: Patch.macs, workspaces: store.workspaces))
        for row in changed { #expect(inbox.workspace(row.id)?.title == row.title) }
    }

    /// Agents asking and being answered (rows leaving Recent for Needs You and back, out of and into
    /// their group runs) beside rows changed in place, across two online Macs in their own order
    /// with groups: each of 300 random updates is an update (an offline Mac's row builds whole), and
    /// after each the inbox is the one a whole build makes.
    @Test func groupedMacOrderUpdatesAreTheWholeBuild() {
        let store = Patch.store(Self.macOrdered(240, macs: ["m1", "m2"]))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Patch.input(store, memo))
        var random = Patch.Generator(state: 11)
        for round in 0..<300 {
            var changed: [Workspace] = []
            for _ in 0..<(1 + random.next(4)) {
                var row = store.workspaces[random.next(store.workspaces.count)]
                guard !changed.contains(where: { $0.id == row.id }) else { continue }
                switch random.next(4) {
                case 0: row.needsAttention.toggle()
                case 1: row.isWorking.toggle()
                case 2: row.lastActivityAt = Patch.now.addingTimeInterval(Double(round))
                default: row.title = "agent r\(round)"
                }
                changed.append(row)
            }
            for macID in Set(changed.map(\.macID)) {
                store.updateWorkspaces(macID: macID, rows: changed.filter { $0.macID == macID })
            }
            let inbox = memo.inbox(Patch.input(store, memo))
            let whole = WorkspaceInbox(scope: .all, macs: Patch.macs, workspaces: store.workspaces)
            #expect(inbox == whole, "round \(round): the updated inbox differs from a whole build")
            if inbox != whole { return }
        }
        #expect(memo.wholeBuilds == 1, "updates were built whole: \(memo.wholeBuilds) whole builds")
    }
}
