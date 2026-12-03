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
        model.reading(100)
        await drain(model)
        // 90 rows shown of a window of 120 (30 read ahead), the reader in their middle.
        let half = (120 - PagedListMemory.readAhead(window: 120)) / 2
        #expect(model.items.contains { $0.id == 100 })
        #expect(model.items.contains { $0.id == 100 + half - 1 }, "the window did not move toward the older rows")
        await model.loadMore()
        await model.loadMore()
        await drain(model)
        #expect(model.items.contains { $0.id == 100 }, "the window moved past the row being read")
        let shown = model.items.map(\.id)
        #expect(shown.firstIndex(of: 100) == half, "the reader is not in the window's middle: \(shown.first ?? -1)...\(shown.last ?? -1)")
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
        let step = PagedListMemory.readAhead(window: 200)
        #expect(down >= 1300 / step && down <= 1500 / step, "the window moved \(down) times over 1500 rows")
        // The reader turns back toward the newest rows: the rows ahead are on that side now.
        for id in stride(from: 1499, through: 0, by: -1) { await step(id) }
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
        // No awaits from here: the read of rows 120...159 stays in flight.
        model.reading(100)
        model.update(Row(id: 150, text: "edited while read"))
        // Row 150 leaves the window (its edit goes to disk), then comes back while the read still runs.
        model.showNewest()
        model.reading(100)
        await drain(model)
        await drain(model)
        #expect(model.items.first { $0.id == 150 }?.text == "edited while read", "the disk's older value replaced the edit")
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
