#if os(iOS)
@testable import CmuxMobileChief
import CmuxMobileDesign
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
