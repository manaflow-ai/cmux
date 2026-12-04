#if os(iOS)
@testable import CmuxMobileChief
import CmuxMobileDesign
import Darwin
import Foundation
import Testing

/// Home's list on the shared ``PagedList`` (acceptance §2 Home, HOME-8, HOME-13, HOME-14, MEM-CAP):
/// the rows' source tells the model only what changed, the model ends with exactly the rows Home
/// shows, a burst of changes is one apply, and at most a window of rows is held in memory.
@MainActor
@Suite(.serialized) struct HomeListPagedTests {
    static func item(_ id: Int, preview: String = "", typing: Bool = false, pinned: Bool = false) -> HomeListItem {
        HomeListItem(id: "c\(id)", kind: .row, title: "Conversation \(id)", preview: preview, isTyping: typing,
                     isPinned: pinned, avatar: "C")
    }

    /// Lets the model apply what its source told it (its flush runs on the next main-queue turn).
    func settle() async throws {
        for _ in 0 ..< 4 { try await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: HOME-8: a row's change is that row's update, in place

    @Test func aChiefTypingIsOneUpdateOfItsRowAndNoMove() {
        let before = (0 ..< 300).map { Self.item($0) }
        var after = before
        after[7].isTyping = true
        let changes = HomeRowsSource.changes(from: before, to: after)
        #expect(changes.count == 1)
        guard case let .update(rows)? = changes.first else {
            Issue.record("expected one update, got \(changes)")
            return
        }
        #expect(rows.map(\.id) == ["c7"])
    }

    @Test func nothingChangedTellsNothing() {
        let rows = (0 ..< 50).map { Self.item($0) }
        #expect(HomeRowsSource.changes(from: rows, to: rows).isEmpty)
    }

    @Test func aRowThatGetsAMessageMovesToTheTopAsNewest() {
        let before = (0 ..< 20).map { Self.item($0) }
        var after = before
        var moved = after.remove(at: 12)
        moved.preview = "new message"
        after.insert(moved, at: 0)
        let changes = HomeRowsSource.changes(from: before, to: after)
        // The other 19 rows keep their order: only the one row moves, told as newest (counted on
        // the pill when the reader is away, SH-11), with its new value.
        let newest = changes.compactMap { change -> [HomeListItem]? in
            if case let .newest(rows) = change { return rows }
            return nil
        }
        #expect(newest.flatMap { $0 }.map(\.id) == ["c12"])
        #expect(newest.flatMap { $0 }.first?.preview == "new message")
        let moves = changes.filter { if case .move = $0 { return true }; return false }
        #expect(moves.isEmpty)
    }

    // MARK: The model ends with exactly Home's rows

    /// Random lists (inserts, removals, moves, edits), each published to a source an unbounded model
    /// listens to: after each, the model holds the published rows in order with their values.
    @Test func theModelFollowsEveryChangeExactly() async throws {
        var seed: UInt64 = 0x5eed
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(max(1, bound)))
        }
        let list = HomeRowsList(window: 100_000, pageSize: 100_000)
        var rows = (0 ..< 60).map { Self.item($0) }
        let model = list.model(for: .init(macID: "m", query: ""), items: rows)
        var fresh = 1000
        for round in 0 ..< 40 {
            for _ in 0 ..< 1 + next(6) {
                switch next(5) {
                case 0:
                    rows.insert(Self.item(fresh), at: next(rows.count + 1))
                    fresh += 1
                case 1:
                    if !rows.isEmpty { rows.remove(at: next(rows.count)) }
                case 2:
                    if !rows.isEmpty { rows.insert(rows.remove(at: next(rows.count)), at: 0) }
                case 3:
                    if rows.count > 1 { rows.insert(rows.remove(at: next(rows.count)), at: next(rows.count)) }
                default:
                    if !rows.isEmpty { rows[next(rows.count)].preview = "edit \(round)" }
                }
            }
            list.publish(rows)
            try await settle()
            #expect(model.items == rows, "round \(round): the model's rows differ from Home's")
        }
    }

    // MARK: HOME-14: a burst of changes before a frame is one apply

    @Test func aThousandEditsBeforeAFrameAreOneApply() async throws {
        let list = HomeRowsList(window: 100_000, pageSize: 100_000)
        var rows = (0 ..< 300).map { Self.item($0) }
        let model = list.model(for: .init(macID: "m", query: ""), items: rows)
        try await settle()
        let before = model.flushes
        for edit in 0 ..< 1000 {
            rows[edit % rows.count].preview = "edit \(edit)"
            list.publish(rows)
        }
        try await settle()
        #expect(model.flushes - before == 1, "1000 edits cost \(model.flushes - before) list updates")
        #expect(model.items == rows)
    }

    // MARK: MEM-CAP / HOME-13 / HOME-PAGE-14: 10,000 conversations, a window in memory

    @Test func tenThousandConversationsHoldAWindowInMemory() async throws {
        let window = HomeRowsList.window
        let list = HomeRowsList(window: window)
        let rows = (0 ..< 10_000).map { Self.item($0, preview: String(repeating: "x", count: 80)) }
        let model = list.model(for: .init(macID: "m", query: ""), items: rows)
        #expect(model.valuesInMemory <= window + 120, "first page: \(model.valuesInMemory) rows in memory")
        // Read every page down to the end, as a reader scrolling to the bottom does.
        var reads = 0
        while model.edge != .end, reads < 400 {
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            try await settle()
            reads += 1
            #expect(model.valuesInMemory <= window + 120, "after \(reads) reads: \(model.valuesInMemory) rows in memory")
        }
        #expect(model.edge == .end)
        #expect(model.total == 10_000, "every conversation is known once")
        #expect(model.valuesInMemory <= window + 120)
    }

    /// The app's resident footprint (phys_footprint, what Xcode's memory gauge and jetsam read), MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// MEM-CAP, resident memory: reading 10,000 conversations to the end and back to the top holds the
    /// footprint flat (the rows away from the reader are on disk, not in memory). The source's own
    /// copy of the Mac's reply is the same before and after, so any growth is the model's.
    @Test func tenThousandConversationsKeepTheFootprintFlat() async throws {
        let list = HomeRowsList()
        let rows = (0 ..< 10_000).map { Self.item($0, preview: String(repeating: "Preview text of a long message. ", count: 8)) }
        let model = list.model(for: .init(macID: "m", query: ""), items: rows)
        await model.loadMore()
        try await settle()
        let start = Self.footprintMB()
        var reads = 0
        var peak = start
        var held = 0
        while model.edge != .end, reads < 400 {
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            try await settle()
            reads += 1
            peak = max(peak, Self.footprintMB())
            held = max(held, model.valuesInMemory)
        }
        // Back to the top, as a reader scrolling up does.
        if let first = model.items.first { model.reading(first.id) }
        try await settle()
        let end = Self.footprintMB()
        Attachment.record("start \(start) MB, peak \(peak) MB, end \(end) MB, max rows held \(held) of \(model.total)",
                          named: "home-10000-footprint.txt")
        print("HOME-MEMCAP rows=\(model.total) held_max=\(held) cap=\(HomeRowsList.window + 120) footprint_start_mb=\(start) footprint_peak_mb=\(peak) footprint_end_mb=\(end)")
        #expect(model.total == 10_000)
        #expect(held <= HomeRowsList.window + 120, "rows held \(held)")
        // 10,000 rows of ~300 bytes each held at once would be several MB of values plus their
        // strings; a window holds 200. The bound leaves room for the allocator and the spill file's
        // page cache, not for the list.
        #expect(peak - start < 24, "footprint grew \(peak - start) MB reading 10,000 conversations")
    }

    // MARK: A list's first rows draw in the frame they come in

    @Test func aListsFirstRowsMakeItsModelAndLaterChangesDoNot() {
        let list = HomeRowsList()
        let empty = list.model(for: .init(macID: "m", query: "x"), items: [])
        #expect(empty.items.isEmpty)
        let rows = (0 ..< 30).map { Self.item($0) }
        let model = list.model(for: .init(macID: "m", query: "x"), items: rows)
        #expect(model !== empty, "an empty list's first rows are a new list")
        #expect(model.items == rows, "drawn at once, from the source's first page")
        var more = rows
        more.insert(Self.item(99), at: 0)
        #expect(list.model(for: .init(macID: "m", query: "x"), items: more) === model, "a list with rows keeps its model")
        #expect(list.made == 2)
    }

    @Test func theMacsListArrivingIsANewList() {
        let list = HomeRowsList()
        let standIn = [HomeListItem(id: "mac-chief", kind: .macChief, title: "Chief", avatar: "C")]
        let before = list.model(for: .init(macID: "m", query: "", macListIn: false), items: standIn)
        #expect(before.items.map(\.id) == ["mac-chief"])
        let rows = (0 ..< 40).map { Self.item($0) }
        let after = list.model(for: .init(macID: "m", query: "", macListIn: true), items: rows)
        #expect(after !== before)
        #expect(after.items == rows, "the Mac's kept rows draw in the frame they come in")
    }

    // MARK: A model that read only the top pages keeps its rows when rows arrive above them

    @Test func rowsArrivingAboveAPartialListKeepTheRowsItHeld() async throws {
        let list = HomeRowsList(window: 100_000, pageSize: 50)
        var rows = (0 ..< 500).map { Self.item($0) }
        let model = list.model(for: .init(macID: "m", query: ""), items: rows)
        await model.loadMore()
        try await settle()
        let held = model.items.map(\.id)
        #expect(held.count == 100)
        rows.insert(contentsOf: (5000 ..< 5010).map { Self.item($0) }, at: 0)
        list.publish(rows)
        try await settle()
        let after = model.items.map(\.id)
        #expect(Array(after.prefix(10)) == (5000 ..< 5010).map { "c\($0)" })
        #expect(Array(after.dropFirst(10)) == held, "the rows the reader had stay, in order")
    }

    // MARK: The pinned grid's cap

    @Test func pinsPastTheGridsCapListAsRowsFirst() {
        func row(_ id: Int, pinned: Bool) -> MacHomeRow {
            MacHomeRow.pooled(wire: ["id": "r\(id)", "kind": "direct", "name": "R \(id)", "pinned": pinned, "pin_position": id])!
        }
        let all = (0 ..< 70).map { row($0, pinned: true) } + (70 ..< 80).map { row($0, pinned: false) }
        var list = MacHomeList(all)
        list.overflowPins(beyond: 60)
        #expect(list.pinned.count == 60)
        #expect(list.rows.prefix(10).map(\.id) == (60 ..< 70).map { "r\($0)" })
        #expect(list.rows.count == 20)
    }
}
#endif
