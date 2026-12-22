#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A minute's turn converts again only the rows whose time reads differently then. Every row converted again at
/// each turn cost 88 ms of one frame at 5000 rows (iPhone 17 Pro simulator, 2026-12-22), though a row last active a
/// day ago draws "1d" and says "yesterday" all day.
@MainActor
@Suite struct WorkspacesMetalMinuteTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    /// Row `index` last active `ago` seconds before `now`.
    static func row(_ index: Int, ago: TimeInterval) -> WorkspacesListItem {
        let ws = Workspace(id: "w\(index)", macID: "mac-1", title: "agent \(index)", directory: "~/p\(index)",
                           branch: "main", tabs: [], lastActivityAt: now.addingTimeInterval(-ago))
        return .row(WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    @Test func aMinutesTurnConvertsTheRowsWhoseTimeChanged() throws {
        // 10 rows of the last hour (their minutes change), 990 from 2 h to 60 days ago, none a whole number of
        // hours or days old at the next minute.
        var items: WorkspacesListItems = [:]
        var ids: [String] = []
        for index in 0..<1000 {
            let ago: TimeInterval = index < 10 ? Double(90 + index * 300) : Double(7_230 + index * 5_000)
            let id = WorkspacesListModel.rowID("w\(index)")
            ids.append(id)
            items[id] = Self.row(index, ago: ago)
        }
        let sections = [ListSectionIDs(id: "recent", items: ids)]
        let builder = WorkspacesMetalSnapshotBuilder()
        let first = builder.snapshot(sections, items: items, now: Self.now)
        #expect(builder.rowsConverted == 1000)
        let later = Self.now.addingTimeInterval(60)
        let next = builder.snapshot(sections, items: items, now: later)
        let turned = builder.rowsConverted - 1000
        #expect(turned == 10, "rows converted at the minute's turn: \(turned)")
        // The rows kept are the same rows; the turned ones read the new minute.
        let before = Dictionary(uniqueKeysWithValues: first.sections[0].rows.map { ($0.id, $0.contentHash) })
        for row in next.sections[0].rows {
            let index = try #require(ids.firstIndex(of: row.id))
            #expect((row.contentHash != before[row.id]) == (index < 10), "row \(index)")
        }
        // Each kept row draws what one converted at the new minute draws.
        for index in [10, 500, 999] {
            let id = ids[index]
            let fresh = WorkspacesMetalSnapshotBuilder.row(id: id, item: items[id]!, section: "recent", spacing: 0,
                                                           now: later, hostedHeight: nil)
            #expect(fresh.contentHash == before[id], "row \(index)")
        }
    }

    /// The list's minute turn hands the engine only the rows whose time changed (by id), not a whole snapshot: at 5000
    /// rows the whole snapshot took 8 ms and the apply 2 more (the list bench's open, 2026-12-22). A snapshot after
    /// it converts nothing again.
    @Test func aMinutesTurnPatchesOnlyTheRowsWhoseTimeChanged() throws {
        var items: WorkspacesListItems = [:]
        var ids: [String] = []
        for index in 0..<1000 {
            let ago: TimeInterval = index < 10 ? Double(90 + index * 300) : Double(7_230 + index * 5_000)
            let id = WorkspacesListModel.rowID("w\(index)")
            ids.append(id)
            items[id] = Self.row(index, ago: ago)
        }
        let sections = [ListSectionIDs(id: "recent", items: ids)]
        let builder = WorkspacesMetalSnapshotBuilder()
        let first = builder.snapshot(sections, items: items, now: Self.now)
        let later = Self.now.addingTimeInterval(60)
        let rows = builder.minuteTurned(items: items, now: later)
        #expect(Set(rows.map(\.id)) == Set(ids.prefix(10)), "rows handed to the engine: \(rows.count)")
        #expect(builder.rowsConverted == 1010)
        let before = Dictionary(uniqueKeysWithValues: first.sections[0].rows.map { ($0.id, $0.contentHash) })
        #expect(rows.allSatisfy { before[$0.id] != $0.contentHash })
        // Nothing turns twice: the same minute again, and a whole snapshot at it, convert nothing.
        #expect(builder.minuteTurned(items: items, now: later).isEmpty)
        let next = builder.snapshot(sections, items: items, now: later)
        #expect(builder.rowsConverted == 1010)
        let turned = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.contentHash) })
        for row in next.sections[0].rows {
            #expect(row.contentHash == (turned[row.id] ?? before[row.id]), "\(row.id)")
        }
    }

    @Test func removedRowsAreDroppedOnlyOnceTheyPileUp() {
        var items: WorkspacesListItems = [:]
        var ids: [String] = []
        for index in 0..<400 {
            let id = WorkspacesListModel.rowID("w\(index)")
            ids.append(id)
            items[id] = Self.row(index, ago: 7_200)
        }
        let builder = WorkspacesMetalSnapshotBuilder()
        _ = builder.snapshot([ListSectionIDs(id: "recent", items: ids)], items: items, now: Self.now)
        // A row removed and put back converts nothing: its entry was kept.
        _ = builder.snapshot([ListSectionIDs(id: "recent", items: Array(ids.dropFirst()))], items: items, now: Self.now)
        _ = builder.snapshot([ListSectionIDs(id: "recent", items: ids)], items: items, now: Self.now)
        #expect(builder.rowsConverted == 400)
    }
}
#endif
