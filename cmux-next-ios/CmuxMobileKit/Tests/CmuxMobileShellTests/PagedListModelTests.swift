import Foundation
import Testing
@testable import CmuxMobileDesign

/// The shared list's order and paging guards (verify/paged-list.md, "Paging guards" and "Memory"):
/// the linked order, one read per edge, a refresh asked twice read once, a refresh's stale answers
/// dropped, a repeated cursor or a run of empty pages stopped, repeated ids shown once, and a
/// windowed model that keeps only its window in memory and reads the rest back from disk.
struct PagedListOrderTests {
    @Test func insertsMovesAndRemovesAnywhere() {
        var order = PagedListOrder<Int>()
        for id in 1...5 { order.append(id) }
        order.insertAtHead(0)
        #expect(order.all() == [0, 1, 2, 3, 4, 5])
        let inserted = order.insert(9, after: 2)
        #expect(inserted)
        #expect(order.all() == [0, 1, 2, 9, 3, 4, 5])
        // A member moves.
        order.insert(5, after: 0)
        #expect(order.all() == [0, 5, 1, 2, 9, 3, 4])
        order.insertAtHead(4)
        #expect(order.all() == [4, 0, 5, 1, 2, 9, 3])
        order.remove(4)
        order.remove(3)
        order.remove(42)
        #expect(order.all() == [0, 5, 1, 2, 9])
        #expect(order.head == 0 && order.tail == 9 && order.count == 5)
        let afterMissing = order.insert(7, after: 42)
        let afterItself = order.insert(1, after: 1)
        #expect(!afterMissing, "an anchor not in the list")
        #expect(!afterItself, "a row after itself")
        #expect(order.ids(from: 5, count: 3) == [5, 1, 2])
        #expect(order.ids(from: 2, count: 10) == [2, 9])
        #expect(order.walkBack(from: 2, steps: 2) == 5)
        #expect(order.walkBack(from: 5, steps: 10) == 0)
        for id in order.all() { order.remove(id) }
        #expect(order.isEmpty && order.head == nil && order.tail == nil)
    }
}

@MainActor
struct PagedListModelGuardTests {
    struct Row: Identifiable, Equatable, Sendable, Codable {
        let id: Int
        var text = ""
    }

    /// A scripted source: each cursor's page, and the cursors read in order.
    @MainActor final class Script {
        var pages: [String: PagedListPage<Row>] = [:]
        var reads: [String] = []
        /// Reads that wait until `release` (a read in flight).
        var held: Set<String> = []
        private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

        func page(_ cursor: String?) async throws -> PagedListPage<Row> {
            let key = cursor ?? "first"
            reads.append(key)
            if held.contains(key) {
                await withCheckedContinuation { waiting[key, default: []].append($0) }
            }
            guard let page = pages[key] else { throw CancellationError() }
            return page
        }

        func release(_ key: String) {
            held.remove(key)
            waiting.removeValue(forKey: key)?.forEach { $0.resume() }
        }

        /// Lets a held read reach its continuation.
        func waitUntilHeld(_ key: String) async {
            for _ in 0..<1000 where waiting[key] == nil { await Task.yield() }
        }
    }

    static func rows(_ range: ClosedRange<Int>) -> [Row] { range.map { Row(id: $0) } }

    /// Lets every disk read queued so far land. The spill answers in order on one queue, and its
    /// stats come back to the main queue after the reads queued before them; a read that lands can
    /// queue another, so a few rounds.
    func drain(_ model: PagedListModel<Row>) async {
        for _ in 0..<4 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                model.spillStats { _, _, _ in done.resume() }
            }
        }
    }

    @Test func aRepeatedCursorStopsTheEdge() async {
        let script = Script()
        script.pages = ["first": PagedListPage(items: Self.rows(0...9), nextCursor: "a"),
                        "a": PagedListPage(items: Self.rows(10...19), nextCursor: "a")]
        let model = PagedListModel<Row>(direction: .down) { try await script.page($0) }
        await model.loadFirst()
        await model.loadMore()
        #expect(model.edge == .end)
        #expect(model.stoppedLoops == 1)
        await model.loadMore()
        #expect(script.reads == ["first", "a"], "the edge read a cursor it already read")
        #expect(model.items.map(\.id) == Array(0...19))
    }

    @Test func aRunOfEmptyPagesStopsTheEdge() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...9), nextCursor: "0")
        for n in 0..<20 { script.pages[String(n)] = PagedListPage(items: [], nextCursor: String(n + 1)) }
        let model = PagedListModel<Row>(direction: .down) { try await script.page($0) }
        await model.loadFirst()
        for _ in 0..<20 { await model.loadMore() }
        #expect(model.edge == .end)
        #expect(model.stoppedLoops == 1)
        #expect(script.reads.count == 1 + PagedListModel<Row>.emptyPageLimit)
    }

    @Test func oneOlderReadAtATime() async {
        let script = Script()
        script.pages = ["first": PagedListPage(items: Self.rows(0...9), nextCursor: "a"),
                        "a": PagedListPage(items: Self.rows(10...19), nextCursor: nil)]
        let model = PagedListModel<Row>(direction: .down) { try await script.page($0) }
        await model.loadFirst()
        script.held = ["a"]
        let first = Task { await model.loadMore() }
        await script.waitUntilHeld("a")
        #expect(model.edge == .loading)
        await model.loadMore()
        await model.loadMore()
        script.release("a")
        await first.value
        #expect(script.reads == ["first", "a"], "a second read of the same edge started")
        #expect(model.edge == .end)
    }

    @Test func aRefreshAskedTwiceReadsOnce() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...9), nextCursor: nil)
        script.held = ["first"]
        let model = PagedListModel<Row>(direction: .down) { try await script.page($0) }
        let one = Task { await model.loadFirst() }
        await script.waitUntilHeld("first")
        let two = Task { await model.loadFirst() }
        for _ in 0..<50 { await Task.yield() }
        script.release("first")
        await one.value
        await two.value
        #expect(script.reads == ["first"])
        #expect(model.items.count == 10)
    }

    @Test func aRefreshDropsTheOlderPageItReplaced() async {
        let script = Script()
        script.pages = ["first": PagedListPage(items: Self.rows(0...9), nextCursor: "a"),
                        "a": PagedListPage(items: Self.rows(10...19), nextCursor: "b")]
        let model = PagedListModel<Row>(direction: .down) { try await script.page($0) }
        await model.loadFirst()
        script.held = ["a"]
        let older = Task { await model.loadMore() }
        await script.waitUntilHeld("a")
        // The source changed: the refresh's first page has nothing in common with the rows shown.
        script.pages["first"] = PagedListPage(items: Self.rows(100...109), nextCursor: "z")
        await model.loadFirst()
        script.release("a")
        await older.value
        #expect(model.items.map(\.id) == Array(100...109), "a page the refresh replaced landed")
        #expect(model.edge == .more)
    }

    @Test func repeatedIdsShowOnce() async {
        let script = Script()
        script.pages = ["first": PagedListPage(items: [Row(id: 0), Row(id: 1), Row(id: 1), Row(id: 2)], nextCursor: "a"),
                        "a": PagedListPage(items: [Row(id: 2), Row(id: 3)], nextCursor: nil)]
        let model = PagedListModel<Row>(direction: .down) { try await script.page($0) }
        await model.loadFirst()
        await model.loadMore()
        #expect(model.items.map(\.id) == [0, 1, 2, 3])
        model.receiveNewest([Row(id: -1), Row(id: -1)])
        #expect(model.items.map(\.id) == [-1, 0, 1, 2, 3])
        #expect(model.total == 5)
    }

    @Test func aFirstPageReadAgainKeepsTheOlderRows() async {
        let script = Script()
        script.pages = ["first": PagedListPage(items: Self.rows(0...9), nextCursor: "a"),
                        "a": PagedListPage(items: Self.rows(10...19), nextCursor: "b")]
        let model = PagedListModel<Row>(direction: .down) { try await script.page($0) }
        await model.loadFirst()
        await model.loadMore()
        // Row 3 went, a new row came, row 5 changed.
        var fresh = [Row(id: -1)] + Self.rows(0...9).filter { $0.id != 3 }
        fresh[5] = Row(id: 5, text: "edited")
        script.pages["first"] = PagedListPage(items: fresh, nextCursor: "a")
        await model.loadFirst()
        #expect(model.items.map(\.id) == [-1, 0, 1, 2, 4, 5, 6, 7, 8, 9] + Array(10...19))
        #expect(model.items.first { $0.id == 5 }?.text == "edited")
        #expect(script.reads == ["first", "a", "first"], "the refresh read the older pages again")
    }

    @Test func aWindowKeepsItsRowsInMemoryAndTheRestOnDisk() async {
        let script = Script()
        for page in 0..<5 {
            let key = page == 0 ? "first" : String(page)
            script.pages[key] = PagedListPage(items: Self.rows(page * 200...page * 200 + 199), nextCursor: page < 4 ? String(page + 1) : nil)
        }
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        await model.loadFirst()
        for _ in 0..<60 where model.edge != .end {
            // Read toward the older end, as a reader scrolling would.
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            await drain(model)
        }
        #expect(model.total == 1000)
        // The rows shown and the rows read ahead of the reader together (I9-4).
        let cap = 200
        #expect(model.valuesInMemory <= cap, "\(model.valuesInMemory) values in memory with a window of 200")
        let onDisk = await withCheckedContinuation { done in model.spillStats { onDisk, _, _ in done.resume(returning: onDisk) } }
        #expect(onDisk >= 800, "only \(onDisk) rows on disk")
        // Back to the newest rows: read back from disk.
        model.showNewest()
        await drain(model)
        #expect(model.items.first?.id == 0, "the newest rows did not come back from disk")
        #expect(model.newerEdge == .end)
        #expect(model.valuesInMemory <= cap)
    }

    // PagedListSection lives in PagedListController.swift, which builds for iOS only.
    #if os(iOS)
    /// MEM-CAP for a list in sections (Workspaces: Needs You, Pinned, Recent): 10,000 rows in one
    /// windowed model, each carrying its section, with the sections built from the window. However
    /// deep the reader goes, the rows held, across every section, stay within the window; the first
    /// sections go to disk with the rest and come back as the reader returns.
    @Test func sectionsOverAWindowHoldOnlyTheWindow() async {
        let script = Script()
        let total = 10_000
        let pageSize = 500
        for page in 0 ..< total / pageSize {
            let key = page == 0 ? "first" : String(page)
            let rows = (page * pageSize ..< (page + 1) * pageSize).map { id in
                Row(id: id, text: id < 30 ? "needs" : id < 60 ? "pinned" : "recent")
            }
            script.pages[key] = PagedListPage(items: rows, nextCursor: page < total / pageSize - 1 ? String(page + 1) : nil)
        }
        let model = PagedListModel<Row>(direction: .down, memory: .window(300)) { try await script.page($0) }
        func sections() -> [PagedListSection<Row>] {
            PagedListSection.runs(of: model.items, key: \.text, header: { $0.capitalized })
        }
        await model.loadFirst()
        #expect(sections().map(\.id).prefix(3) == ["needs", "pinned", "recent"])
        var worst = 0
        for _ in 0 ..< 200 where model.edge != .end {
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            await drain(model)
            worst = max(worst, model.valuesInMemory, sections().reduce(0) { $0 + $1.items.count })
        }
        #expect(model.total == total)
        // The rows shown and the rows read ahead together (I9-4); the sections show only the rows shown.
        let cap = 300
        #expect(worst <= cap, "\(worst) rows held across the sections with a window of 300")
        // Deep in Recent: the first sections are on disk, not held beside the window.
        #expect(!sections().contains { $0.id == "needs" }, "Needs You stayed in memory while the reader was deep in Recent")
        model.showNewest()
        await drain(model)
        #expect(sections().first?.id == "needs", "Needs You did not come back from disk")
        #expect(model.valuesInMemory <= cap)
    }

    /// Sections from runs: consecutive rows with one key make one section; a key that comes back
    /// later is a section of its own with a unique id.
    @Test func runsMakeOneSectionPerRunWithUniqueIDs() {
        let rows = ["a", "a", "b", "a", "a", "c"].enumerated().map { Row(id: $0.offset, text: $0.element) }
        let sections = PagedListSection.runs(of: rows, key: \.text, header: { "H \($0)" }, footer: { $0 == "c" ? "F" : nil })
        #expect(sections.map(\.id) == ["a", "b", "a#2", "c"])
        #expect(sections.map { $0.items.map(\.id) } == [[0, 1], [2], [3, 4], [5]])
        #expect(sections.map(\.header) == ["H a", "H b", "H a", "H c"])
        #expect(sections.map(\.footer) == [nil, nil, nil, "F"])
    }
    #endif

    /// The list asks for the next rows on every scroll step near the edge: asking twice before the
    /// first answer lands must not move the window twice, past the row being read. The window keeps
    /// the reader in its middle, so a reader near the window's older end moves it toward the older
    /// rows, and asking again moves nothing.
    @Test func askingTwiceMovesTheWindowOnce() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(120)) { try await script.page($0) }
        await model.loadFirst()
        // 90 rows shown of a window of 120 (30 read ahead), 0...89; a reader as far from their middle
        // as the rows read ahead reach: the window moves by them (30...119).
        let reader = 75
        model.reading(reader)
        await drain(model)
        let half = (120 - PagedListMemory.readAhead(window: 120)) / 2
        #expect(model.items.contains { $0.id == reader })
        #expect(model.items.contains { $0.id == reader + half - 1 }, "the window did not move toward the older rows")
        await model.loadMore()
        await model.loadMore()
        await drain(model)
        #expect(model.items.contains { $0.id == reader }, "the window moved past the row being read")
        let shown = model.items.map(\.id)
        #expect(shown.firstIndex(of: reader) == half, "the reader is not in the window's middle: \(shown.first ?? -1)...\(shown.last ?? -1)")
        // Asked again with the rows back: the window already keeps the reader in its middle.
        await model.loadMore()
        await drain(model)
        #expect(model.items.map(\.id) == shown, "asking again moved the window")
    }

    /// I9-4: a window that moves under a reader going row by row (a fast scroll) takes the rows it
    /// reaches from the ones read ahead: every move lands whole at once, the rows that leave and the
    /// rows that come in one update, with no row still on its way from disk (no edge spinning, no
    /// second update when the disk answers). Both ways, past a turn. Memory stays within the window
    /// and the rows read ahead.
    @Test func aMovingWindowNeverWaitsOnTheDisk() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...1999), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        await model.loadFirst()
        await drain(model)
        let cap = 200
        let span = 200 - PagedListMemory.readAhead(window: 200)
        var waited: [Int] = []
        func step(_ id: Int) async {
            let moves = model.windowMoves
            model.reading(id)
            // The list asks for both ends on every scroll step while they are near (short rows, a
            // tall screen): the reader's own direction holds.
            await model.loadMore()
            model.loadNewer()
            if model.windowMoves != moves {
                // The move's one update: whole, and nothing left to read for it.
                if model.items.count != span || model.edge == .loading || model.newerEdge == .loading { waited.append(id) }
                #expect(model.items.contains { $0.id == id }, "the window moved past the row being read, \(id)")
            }
            #expect(model.valuesInMemory <= cap, "\(model.valuesInMemory) values in memory at row \(id)")
            // The time between two rows of a scroll: the reads ahead land.
            await drain(model)
        }
        for id in 0 ..< 1500 { await step(id) }
        let down = model.windowMoves
        // A move each read-ahead's worth of rows (50), no more often: each one is a list update.
        let every = PagedListMemory.readAhead(window: 200)
        #expect(down >= 1300 / every && down <= 1500 / every, "the window moved \(down) times over 1500 rows")
        // The reader turns back toward the newest rows: the rows ahead are on that side now.
        for id in (0 ..< 1500).reversed() { await step(id) }
        #expect(model.windowMoves > down, "the window did not follow the reader back")
        #expect(waited.isEmpty, "moves that waited on the disk at rows \(waited.prefix(10))")
        #expect(model.items.first?.id == 0)
        #expect(model.lostRows == 0)
    }

    /// An edit that lands while the row's disk read runs is newer than what the read returns.
    @Test func anEditDuringADiskReadWins() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(120)) { try await script.page($0) }
        await model.loadFirst()
        // No awaits from here. The window moves to 30...119 and reads 120...149 ahead: row 140's read
        // stays in flight.
        model.reading(75)
        model.update(Row(id: 140, text: "edited while read"))
        // Row 140 is held read ahead; the jump to the newest rows sends it (and its edit) to disk,
        // then it comes into the window (60...149) while the first read still runs.
        model.showNewest()
        model.reading(75)
        model.reading(105)
        await drain(model)
        await drain(model)
        #expect(model.items.first { $0.id == 140 }?.text == "edited while read", "the disk's older value replaced the edit")
    }

    /// The same edit to a row read ahead (not yet in the window): the read's older value is dropped
    /// and the row read again, so the rows ahead are all there when the window moves to them.
    @Test func anEditToARowReadAheadDuringItsReadWins() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(120)) { try await script.page($0) }
        await model.loadFirst()
        model.reading(75)
        model.update(Row(id: 140, text: "edited while read"))
        model.showNewest()
        model.reading(75)
        await drain(model)
        await drain(model)
        // Rows 120...149 are read ahead: the window takes them as it moves, 140 with its edit.
        let moves = model.windowMoves
        model.reading(105)
        #expect(model.windowMoves == moves + 1)
        #expect(model.edge != .loading, "the move waited on the disk for a row read ahead")
        #expect(model.items.first { $0.id == 140 }?.text == "edited while read", "the disk's older value replaced the edit")
    }

    /// I9-4: with a list that sizes rows (``PagedListModel/prepare``), the rows read ahead are handed
    /// to it once they have all landed, nearest the window first, and a move the reader is due
    /// waits until it has sized them: the move's update then lays them out at known heights. A
    /// reader that nears the window's end first moves it at once.
    @Test func aMoveWaitsForTheListToSizeItsRows() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...1999), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        var asked: [[Int]] = []
        var answer: (@MainActor (Bool) -> Void)?
        model.prepare = { rows, done in
            asked.append(rows.map(\.id))
            answer = done
        }
        await model.loadFirst()
        await drain(model)
        // 150 shown (0...149), 150...199 read ahead and handed to the list.
        #expect(asked == [Array(150 ..< 200)], "asked to size \(asked.map { "\($0.first ?? -1)...\($0.last ?? -1)" })")
        let moves = model.windowMoves
        // Past the point a move is due (125), 19 rows from the window's end: it waits.
        model.reading(130)
        #expect(model.windowMoves == moves, "the window moved before its rows were sized")
        #expect(model.items.last?.id == 149)
        model.reading(131)
        #expect(model.windowMoves == moves)
        // A row back (a fling's last row, a finger easing back) is no turn: the rows read ahead stay.
        model.reading(130)
        model.reading(131)
        #expect(model.windowMoves == moves)
        #expect(asked.count == 1, "a one-row jitter dropped the rows read ahead")
        answer?(true)
        #expect(model.windowMoves == moves + 1, "the window did not move once its rows were sized")
        // By the rows read ahead (50...199), all in memory, though the reader went on while it waited.
        #expect(model.items.first?.id == 50 && model.items.last?.id == 199)
        #expect(model.edge != .loading, "the move waited on the disk")
        #expect(model.preparedMoves == 1 && model.unpreparedMoves == 0)
        #expect(model.valuesInMemory <= 200)
        await drain(model)
        // The next rows ahead are handed over in turn.
        #expect(asked.count == 2 && asked.last?.first == 200, "the next rows ahead were not handed over: \(asked.count)")
    }

    /// A screen showing more rows than the window's middle leaves (a tall sheet of short rows): its
    /// top row never strays far enough to move the window, so the list's ask at the window's end
    /// moves it, by the rows read ahead. Before, the window stopped there for good, its edge spinning.
    @Test func aTallScreenAtTheWindowsEndMovesItWhenTheListAsks() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(120)) { try await script.page($0) }
        await model.loadFirst()
        await drain(model)
        // 90 shown (0...89), 30 rows on screen: the top row goes at most to 60.
        model.screenRows = 30
        for id in 0 ... 60 {
            model.reading(id)
            await model.loadMore()
            await drain(model)
        }
        #expect(model.windowMoves > 0, "the window never moved under a screen at its end")
        #expect((model.items.last?.id ?? 0) > 89, "the rows past the window never came: \(model.items.last?.id ?? -1)")
        #expect(model.items.contains { $0.id == 60 }, "the window moved past the row being read")
        #expect(model.valuesInMemory <= 120)
    }

    /// The same in both directions, with a screen of 30 and of 60 rows over a window of 120 (90
    /// shown): every row on screen, the cut row above the reported one included, stays in the list
    /// through the move (an `.up` list's screen runs from its top row toward the newer rows, a
    /// `.down` list's toward the older). The move never brings the other end near: the list's asks
    /// for both ends on every step after it move nothing more (a 60-row screen moved back and forth
    /// for good). A 30-row screen then goes back to the newer rows by itself.
    @Test(arguments: [(PagedListDirection.down, 30), (.down, 60), (.up, 30), (.up, 60)])
    func aMoveAtTheWindowsEndKeepsEveryRowOnScreen(direction: PagedListDirection, rows: Int) async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: direction, memory: .window(120)) { try await script.page($0) }
        await model.loadFirst()
        await drain(model)
        model.screenRows = rows
        // The ids on screen with the reported (top) row `top`, with the cut row before it.
        func screen(top: Int) -> [Int] { direction == .down ? Array(top - 1 ..< top + rows) : Array(top - rows + 1 ... top + 1) }
        func check(_ shown: [Int], _ what: String) {
            let held = Set(model.items.map(\.id))
            let gone = shown.filter { $0 >= 0 && !held.contains($0) }
            #expect(gone.isEmpty, "\(direction) \(rows) rows, \(what): rows on screen left the list: \(gone.prefix(5))")
        }
        // The screen at the window's older end (row 89).
        let olderTop = direction == .down ? 90 - rows : 89
        model.reading(olderTop)
        await model.loadMore()
        await drain(model)
        #expect(model.windowMoves == 1, "\(direction) \(rows): no move toward the older rows")
        #expect((model.items.map(\.id).max() ?? 0) > 89, "\(direction) \(rows): the rows past the window never came")
        check(screen(top: olderTop), "older")
        // The list asks for both ends on every step: nothing moves back.
        for _ in 0 ..< 5 {
            await model.loadMore()
            model.loadNewer()
            await drain(model)
        }
        #expect(model.windowMoves == 1, "\(direction) \(rows): the window moved \(model.windowMoves - 1) more times between its ends")
        check(screen(top: olderTop), "after the asks")
        guard rows == 30 else { return }
        // Back to the window's newer end (row 30): the reader's own move.
        let newerTop = direction == .down ? 30 : 30 + rows - 1
        model.reading(newerTop)
        await drain(model)
        #expect(model.windowMoves == 2, "\(direction) \(rows): no move toward the newer rows")
        #expect(model.items.contains { $0.id == 0 })
        check(screen(top: newerTop), "newer")
    }

    /// A screen nearly as tall as the window has both ends near: the list's asks for both on every
    /// step move nothing (each move would only bring the other end near). The window is off the
    /// list's head, so both asks are live.
    @Test func aScreenNearBothEndsMovesNothingWhenTheListAsksForBoth() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(120)) { try await script.page($0) }
        await model.loadFirst()
        await drain(model)
        // Off the head first: a 1-row reader at 75 moves the window to 30...119.
        model.reading(75)
        await drain(model)
        let moves = model.windowMoves
        #expect(moves == 1 && model.items.first?.id == 30)
        model.screenRows = 80
        model.reading(36)
        for _ in 0 ..< 10 {
            await model.loadMore()
            model.loadNewer()
            await drain(model)
        }
        #expect(model.windowMoves == moves, "the window moved \(model.windowMoves - moves) times between its ends")
    }

    /// The margin a waiting move keeps is counted from the screen's leading row, not its top one:
    /// with 20 rows on screen, a move due with the top row at 125 (the screen ending at 144, 5 rows
    /// from the window's end) goes at once.
    @Test func aWaitingMoveCountsItsMarginFromTheScreensLeadingRow() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...1999), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        model.prepare = { _, _ in }
        await model.loadFirst()
        await drain(model)
        model.screenRows = 20
        let moves = model.windowMoves
        model.reading(125)
        #expect(model.windowMoves == moves + 1, "the move waited with the screen at the window's end")
    }

    /// A live list (Home: a Chief that posts moves to the top, 10 times a second) shifts the rows
    /// ahead by one with each move out of the window. The sizing running is not restarted for it:
    /// what it sized counts, the rest is asked for once it answers, and the move that waits goes
    /// once all but a few rows are sized (it measured none before: every move went unsized).
    @Test func liveMovesDuringSizingDoNotRestartIt() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        var asked: [[Int]] = []
        var answers: [@MainActor (Bool) -> Void] = []
        model.prepare = { rows, done in
            asked.append(rows.map(\.id))
            answers.append(done)
        }
        await model.loadFirst()
        await drain(model)
        #expect(asked.count == 1)
        // Off the head first (a move within the head's window shifts nothing ahead): 50...199,
        // and 200...249 read ahead and handed over.
        model.reading(130)
        answers.last?(true)
        await drain(model)
        #expect(model.windowMoves == 1 && model.items.first?.id == 50)
        #expect(asked.count == 2 && asked.last?.first == 200, "the next rows ahead were not handed over")
        // Due again (index 130), 19 rows from the end: it waits.
        model.reading(180)
        let moves = model.windowMoves
        #expect(moves == 1, "the move did not wait")
        // Rows in the window move to the top while the sizing runs: each shifts the rows ahead by one.
        for id in [60, 70, 80] {
            model.receive([.move(id, after: nil)])
            await drain(model)
        }
        #expect(asked.count == 2, "the sizing was asked again \(asked.count - 2) times while it ran")
        #expect(model.windowMoves == moves, "the move went before the sizing answered")
        answers.last?(true)
        await drain(model)
        // 47 of the 50 ahead were sized; the 3 that shifted in are asked for (all 50: the list skips
        // the ones it sized), and the move goes (its new rows ahead are asked for once they land).
        #expect(asked.count >= 3, "the rest were not asked for")
        #expect(asked.count >= 3 && asked[2].count == 50, "asked \(asked.count >= 3 ? asked[2].count : 0) rows")
        #expect(model.windowMoves == moves + 1, "the move still waits with 3 rows unsized")
        #expect(model.preparedMoves == 2)
        #expect(model.valuesInMemory <= 200)
    }

    /// A move that goes ahead unsized (the reader reached the window's end first) leaves the sizing
    /// running for rows no longer ahead: the new rows ahead are asked for at once, not after it.
    @Test func aSizingForRowsNoLongerAheadIsReplaced() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...1999), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        var asked: [[Int]] = []
        var answers: [@MainActor (Bool) -> Void] = []
        model.prepare = { rows, done in
            asked.append(rows.map(\.id))
            answers.append(done)
        }
        await model.loadFirst()
        await drain(model)
        #expect(asked.count == 1 && asked.first?.first == 150)
        // Within the margin of the window's end, the sizing unanswered: the move goes unsized.
        model.reading(140)
        await drain(model)
        #expect(model.unpreparedMoves == 1)
        #expect(asked.count == 2, "the new rows ahead waited behind the sizing of rows no longer ahead")
        #expect(asked.last?.first == 200, "asked for \(asked.last?.first ?? -1)...")
        // The replaced sizing answering late counts for nothing.
        answers.first?(true)
        #expect(asked.count == 2)
        // The current one answering lets the next move go sized.
        answers.last?(true)
        await drain(model)
        model.reading(180)
        await drain(model)
        #expect(model.preparedMoves == 1, "the move after it went unsized")
        #expect(model.valuesInMemory <= 200)
    }

    /// A list attached after the rows read ahead landed (a source with its first page on hand
    /// stages them as the model is made) is asked to size them at once.
    @Test func aListAttachedLaterIsAskedToSizeTheRowsAlreadyAhead() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...1999), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        await model.loadFirst()
        await drain(model)
        var asked: [[Int]] = []
        model.prepare = { rows, _ in asked.append(rows.map(\.id)) }
        #expect(asked == [Array(150 ..< 200)], "the rows already ahead were not handed to the list")
    }

    /// A move waiting for its rows' sizes goes ahead without them once the reader is within a
    /// screen of the window's end (``PagedListModel/edgeMargin(_:)``): the reader never reaches an
    /// edge that waits on the sizing.
    @Test func aReaderNearTheWindowsEndMovesItWithoutWaiting() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...1999), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(200)) { try await script.page($0) }
        var asked = 0
        model.prepare = { _, _ in asked += 1 }
        await model.loadFirst()
        await drain(model)
        #expect(asked == 1)
        let moves = model.windowMoves
        model.reading(130)
        #expect(model.windowMoves == moves)
        // 149 - 140 = 9 rows from the end: at most the margin (12).
        model.reading(140)
        #expect(model.windowMoves == moves + 1, "the reader reached the window's end with the move still waiting")
        #expect(model.items.contains { $0.id == 140 } && model.items.contains { $0.id == 199 })
        #expect(model.unpreparedMoves == 1)
        #expect(model.edge != .loading, "the move waited on the disk")
    }

    @Test func anEditToARowOnDiskComesBackEdited() async {
        let script = Script()
        script.pages["first"] = PagedListPage(items: Self.rows(0...399), nextCursor: nil)
        let model = PagedListModel<Row>(direction: .down, memory: .window(120)) { try await script.page($0) }
        await model.loadFirst()
        #expect(model.items.first?.id == 0)
        // Row 300 is on disk; an edit to it lands there, and reading it back shows the edit.
        model.update(Row(id: 300, text: "edited on disk"))
        model.reading(model.items.last?.id)
        for _ in 0..<40 where !model.items.contains(where: { $0.id == 300 }) {
            model.reading(model.items.last?.id)
            await model.loadMore()
            await drain(model)
        }
        #expect(model.items.first { $0.id == 300 }?.text == "edited on disk")
    }
}
