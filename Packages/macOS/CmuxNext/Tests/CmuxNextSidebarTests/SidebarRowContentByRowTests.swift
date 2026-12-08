import AppKit
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The row content cache keeps one content per row (`RowContentCache`), so a list of any size is answered from it.
/// Kept by the whole key it started over at 4,096 contents: a list of 5,000 rows made every row's content again on
/// every layout pass (four Rust calls a row; the 15,000-row arm of the large-session benchmark), and a list of 2,100
/// as soon as the Cmd-1…9 order laid it out beside the list. Prints `SIDEBAR-ROW-CONTENT` lines with the counts and
/// the thread CPU time of each pass; the times are measured, not asserted.
@MainActor @Suite(.serialized)
struct SidebarRowContentByRowTests {
    static func workspace(_ id: String, title: String? = nil) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(id), title: title ?? "title \(id)", directory: "~/Projects/repo-\(id)",
                         branch: "lane/branch-\(id)", process: "claude", kind: .harness, kindBrand: "claude")
    }

    static func sections(_ total: Int) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        return [SidebarSection(kind: .machine(machine), nodes: (0 ..< total).map { .workspace(workspace("ws-\($0)")) })]
    }

    /// The contents `body` made through `cache`, and its thread CPU milliseconds.
    static func made(_ cache: RowContentCache, _ body: () -> Void) -> (contents: Int, ms: Double) {
        let (before, start) = (cache.makes, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
        body()
        return (cache.makes - before, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000)
    }

    static func report(_ label: String, _ pass: (contents: Int, ms: Double)) {
        print(String(format: "SIDEBAR-ROW-CONTENT %@: %d contents made, %.1f ms", label, pass.contents, pass.ms))
    }

    /// A layout pass over 5,000 unchanged rows makes no content; kept by the whole key it made a cache-full again.
    @Test(arguments: [true, false])
    func aRelayoutOfALongListMakesNoContent(byRow: Bool) {
        var options = SidebarLayoutOptions()
        options.rowContents = RowContentCache(byRow: byRow)
        let (cache, sections, kept) = (options.rowContents, Self.sections(5_000), byRow ? "by row" : "by key")
        var first = SidebarLayout.empty
        let cold = Self.made(cache) { first = SidebarLayout.make(sections: sections, metrics: .standard, options: options) }
        Self.report("5,000 rows, \(kept), first layout", cold)
        #expect(cold.contents == 5_000)

        var again = SidebarLayout.empty
        let warm = Self.made(cache) { again = SidebarLayout.make(sections: sections, metrics: .standard, options: options) }
        Self.report("5,000 rows, \(kept), layout with nothing changed", warm)
        #expect(again == first)
        if byRow { #expect(warm.contents == 0) } else { #expect(warm.contents >= RowContentCache.limit) }

        // One row renamed: its content is made and takes the old one's place; the rows are a fresh cache's rows.
        var changed = sections
        changed[0].nodes[7] = .workspace(Self.workspace("ws-7", title: "renamed"))
        var renamed = SidebarLayout.empty
        let one = Self.made(cache) { renamed = SidebarLayout.make(sections: changed, metrics: .standard, options: options) }
        Self.report("5,000 rows, \(kept), layout with one row renamed", one)
        if byRow { #expect(one.contents == 1 && cache.held == 5_000) }
        options.rowContents = RowContentCache(byRow: byRow)
        #expect(renamed == SidebarLayout.make(sections: changed, metrics: .standard, options: options))
    }

    /// The list's own reload at 5,000 rows: nothing changed, a selection change and two rows swapped make no content,
    /// and a row written in place makes one.
    @Test func aReloadOfALongListMakesOnlyWhatChanged() {
        let model = SidebarModel(sections: Self.sections(5_000))
        let list = SidebarListView(model: model)
        list.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        let cache = model.rowContents
        Self.report("5,000 rows, first reload", Self.made(cache) { list.reload(animated: false) })
        #expect(cache.makes >= 5_000)

        let unchanged = Self.made(cache) { list.reload(animated: false) }
        Self.report("5,000 rows, reload with nothing changed", unchanged)
        #expect(unchanged.contents == 0)

        let patched = Self.made(cache) {
            #expect(model.patchWorkspaces([Self.workspace("ws-9", title: "renamed")]))
            list.reload(animated: false)
        }
        Self.report("5,000 rows, reload after one row written in place", patched)
        #expect(patched.contents == 1)

        model.activeWorkspaceID = WorkspaceID("ws-700")
        let selected = Self.made(cache) { list.reload(animated: false) }
        Self.report("5,000 rows, reload after a selection change", selected)
        #expect(selected.contents == 0)

        var moved = model.sections
        moved[0].nodes.swapAt(3, 400)
        let swapped = Self.made(cache) {
            model.setSections(moved)
            list.reload(animated: false)
        }
        Self.report("5,000 rows, two rows swapped and reloaded", swapped)
        #expect(swapped.contents == 0)
    }

    /// The Cmd-1…9 order lays the list out with its own options (`SidebarModel.itemOrder`): another look of every row,
    /// in the same cache. Each look keeps its rows; by the whole key, 2,100 rows twice are past the 4,096 contents.
    @Test(arguments: [true, false])
    func theShortcutOrdersLayoutKeepsTheListsContents(byRow: Bool) {
        let model = SidebarModel(sections: Self.sections(2_100))
        var (list, order) = (model.listOptions(), model.rowOptions())
        let (cache, kept) = (RowContentCache(byRow: byRow), byRow ? "by row" : "by key")
        (list.rowContents, order.rowContents) = (cache, cache)
        func pass(_ options: SidebarLayoutOptions) -> (contents: Int, ms: Double) {
            Self.made(cache) { _ = SidebarLayout.make(sections: model.sections, metrics: .standard, options: options) }
        }
        #expect(pass(list).contents == 2_100)
        #expect(pass(order).contents == 2_100)
        let (listAgain, orderAgain) = (pass(list), pass(order))
        Self.report("2,100 rows, \(kept), the list's layout after the order's", listAgain)
        Self.report("2,100 rows, \(kept), the order's layout after the list's", orderAgain)
        if byRow {
            #expect(listAgain.contents == 0 && orderAgain.contents == 0)
            #expect(cache.held == 4_200)
        } else {
            #expect(listAgain.contents + orderAgain.contents >= RowContentCache.limit)
        }
    }

    /// The model's own order and list layouts, in the model's cache: after a structural change both lay out again and
    /// neither makes a content.
    @Test func theModelsOrderAndListShareItsCache() {
        let model = SidebarModel(sections: Self.sections(2_100))
        let cache = model.rowContents
        func layOut() -> SidebarItemOrder {
            _ = SidebarLayout.make(sections: model.sections, metrics: .standard, options: model.listOptions())
            return model.itemOrder
        }
        let first = layOut()
        #expect(first.rows.count == 2_100)
        #expect(cache.makes == 4_200)
        var moved = model.sections
        moved[0].nodes.swapAt(3, 400)
        model.setSections(moved)
        let both = Self.made(cache) { #expect(layOut() != first) }
        Self.report("2,100 rows, the model's list and Cmd-1…9 order after two rows swapped", both)
        #expect(both.contents == 0)
    }

    static let look = RowContentCache.Look(asTabs: false, expanded: false, relative: false, now: Date(timeIntervalSince1970: 0),
                                           preferences: .defaults)

    /// One pass over `rows` and its end, as `SidebarLayout.make` runs one; the contents it made.
    static func pass(_ cache: RowContentCache, _ rows: [SidebarWorkspace], _ blank: WorkspaceRowContent) -> Int {
        let before = cache.makes
        for ws in rows { _ = cache.content(.init(workspace: ws, machine: nil, look: look)) { blank } }
        cache.passEnded()
        return cache.makes - before
    }

    /// Rows that left the list leave the cache: 35,000 rows pass through a list of 5,000, the cache never holds three
    /// lists of them, and no listed row's content is made twice.
    @Test func rowsThatLeftTheListLeaveTheCache() {
        let (cache, blank) = (RowContentCache(byRow: true), SidebarLayoutOptions().rowContent(Self.workspace("blank"), machine: nil))
        var listed = (0 ..< 5_000).map { Self.workspace("a-\($0)") }
        #expect(Self.pass(cache, listed, blank) == 5_000)
        var most = cache.held
        for round in 0 ..< 24 {
            // 1,250 rows close and 1,250 open, then a pass with nothing new.
            for slot in 0 ..< 1_250 { listed[(round * 1_250 + slot) % 5_000] = Self.workspace("n-\(round)-\(slot)") }
            #expect(Self.pass(cache, listed, blank) == 1_250, "round \(round): a listed row's content was made again")
            #expect(Self.pass(cache, listed, blank) == 0, "round \(round): a pass with nothing new made a content")
            most = max(most, cache.held)
        }
        print("SIDEBAR-ROW-CONTENT 35,000 rows through a list of 5,000: at most \(most) contents held, \(cache.held) at the end")
        #expect(most < 3 * 5_000)
        // A row that closed in the first round is gone: asked for again, it is made.
        #expect(Self.pass(cache, [Self.workspace("a-0")], blank) == 1)
    }

    /// A pass over a part of the list lets no row go: a filter shows 20 rows of 6,000 while 7,000 matching rows
    /// arrive, and the 6,000 are answered when it clears. A list that shrank for good is let go at twice the room.
    @Test func aPassOverAPartOfTheListLetsNoRowGo() {
        let (cache, blank) = (RowContentCache(byRow: true), SidebarLayoutOptions().rowContent(Self.workspace("blank"), machine: nil))
        let listed = (0 ..< 6_000).map { Self.workspace("a-\($0)") }
        #expect(Self.pass(cache, listed, blank) == 6_000)
        var arrived: [SidebarWorkspace] = []
        for round in 0 ..< 10 {
            let new = (0 ..< 700).map { Self.workspace("n-\(round)-\($0)") }
            arrived += new
            #expect(Self.pass(cache, Array(listed.prefix(20)) + new, blank) == 700)
        }
        #expect(cache.held == 13_000)
        #expect(Self.pass(cache, listed + arrived, blank) == 0, "the rows the filter hid were made again")

        // The list is 500 rows from here on, new ones every pass: the 13,000 go once the table holds twice its room.
        var most = cache.held
        for round in 0 ..< 120 {
            _ = Self.pass(cache, (0 ..< 500).map { Self.workspace("s-\(round)-\($0)") }, blank)
            most = max(most, cache.held)
        }
        print("SIDEBAR-ROW-CONTENT a list that shrank from 13,000 rows to 500: at most \(most) contents held, \(cache.held) at the end")
        #expect(most <= 2 * 26_000)
        #expect(cache.held <= 2 * RowContentCache.limit)
    }

    /// A row that leaves the list outside a pass is forgotten then: no pass's end would let it go. A list of 5,000 rows
    /// with a cache-full and more of rows that open, are asked for once and close holds its 5,000, and they are answered.
    @Test func aForgottenRowLeavesEveryLook() {
        let (cache, blank) = (RowContentCache(byRow: true), SidebarLayoutOptions().rowContent(Self.workspace("blank"), machine: nil))
        let listed = (0 ..< 5_000).map { Self.workspace("a-\($0)") }
        #expect(Self.pass(cache, listed, blank) == 5_000)
        var other = Self.look
        other.expanded = true
        for round in 0 ..< RowContentCache.limit + 500 {
            let ws = Self.workspace("n-\(round)")
            for look in [Self.look, other] { _ = cache.content(.init(workspace: ws, machine: nil, look: look)) { blank } }
            #expect(cache.held == 5_002)
            cache.forget(ws.id)
            #expect(cache.held == 5_000)
        }
        #expect(Self.pass(cache, listed, blank) == 0, "a listed row's content went with the closed rows")
        // The pass that ended counted its own rows only: the next one lets nothing go either.
        #expect(Self.pass(cache, listed, blank) == 0 && cache.held == 5_000)

        // Kept by the whole key there is no row to forget.
        let byKey = RowContentCache(byRow: false)
        _ = byKey.content(.init(workspace: listed[0], machine: nil, look: Self.look)) { blank }
        byKey.forget(listed[0].id)
        #expect(byKey.held == 1)
    }

    /// A row a splice closes leaves the cache: a create, the row's first patch and a close follow each other with no
    /// layout pass between them (`SidebarLayout.insertLoose`, the list's row patch, `removeLoose`), and by row every
    /// such cycle left a content behind. A move's row comes back, so its content stays.
    @Test func aRowASpliceClosesLeavesTheCache() {
        var options = SidebarLayoutOptions()
        options.rowContents = RowContentCache(byRow: true)
        let cache = options.rowContents
        var section = Self.sections(40)[0]
        var layout = SidebarLayout.make(sections: [section], metrics: .standard, options: options)
        #expect(cache.held == 40)
        let rounds = RowContentCache.limit + 500
        var (spliced, most) = (0, cache.held)
        for round in 0 ..< rounds {
            let ws = Self.workspace("new-\(round)")
            section.nodes.insert(.workspace(ws), at: 20)
            let created = SidebarRowInsertion(from: 0, to: 1, content: 0, section: section, node: 20)
            if layout.insertLoose(created, metrics: .standard, options: options) { spliced += 1 }
            // The row's first patch asks the cache (`SidebarListView.patchRows`), which keeps the content.
            _ = options.rowContent(ws, machine: nil)
            most = max(most, cache.held)
            section.nodes.remove(at: 20)
            let closed = SidebarRowRemoval(from: 0, to: 1, content: 0, section: section, node: 20, workspace: ws, insertion: nil)
            if layout.removeLoose(closed, metrics: .standard, options: options) { spliced += 1 }
        }
        print("SIDEBAR-ROW-CONTENT \(rounds) rows opened, patched and closed by splices in a list of 40: at most \(most) "
            + "contents held, \(cache.held) at the end, \(spliced) of \(2 * rounds) splices applied")
        #expect(spliced == 2 * rounds, "a create or a close was not spliced: the list would have been laid out in full")
        #expect(most == 41 && cache.held == 40)
        #expect(layout == SidebarLayout.make(sections: [section], metrics: .standard, options: options))

        // A move: the row out and back in at its new place (`SidebarListView.spliceRemoval`). Its content is kept.
        guard case let .workspace(mover) = section.nodes[5] else { return }
        var without = section
        without.nodes.remove(at: 5)
        section = without
        section.nodes.insert(.workspace(mover), at: 30)
        let back = SidebarRowInsertion(from: 0, to: 1, content: 0, section: section, node: 30)
        let out = SidebarRowRemoval(from: 0, to: 1, content: 0, section: without, node: 5, workspace: mover, insertion: back)
        let wentOut = layout.removeLoose(out, metrics: .standard, options: options)
        let cameBack = layout.insertLoose(back, metrics: .standard, options: options)
        #expect(wentOut && cameBack)
        #expect(cache.held == 40)
        let askedAgain = Self.made(cache) { _ = options.rowContent(mover, machine: nil) }
        #expect(askedAgain.contents == 0)
    }

    /// A hit is the whole key: an equal row made apart is answered, another machine label or another value is made, and
    /// a look past the ones kept takes the place of the one asked longest ago.
    @Test func aHitIsTheWholeKey() {
        let (cache, blank) = (RowContentCache(byRow: true), SidebarLayoutOptions().rowContent(Self.workspace("blank"), machine: nil))
        func asked(_ ws: SidebarWorkspace, machine: String? = nil, look: RowContentCache.Look = Self.look) -> Int {
            let before = cache.makes
            _ = cache.content(.init(workspace: ws, machine: machine, look: look)) { blank }
            return cache.makes - before
        }
        let row = Self.workspace("x")
        #expect(asked(row) == 1 && asked(row) == 0)
        #expect(!row.isSameCopy(as: Self.workspace("x")) && asked(Self.workspace("x")) == 0)
        #expect(asked(row, machine: "build mini") == 1 && asked(row) == 1)
        #expect(asked(Self.workspace("x", title: "renamed")) == 1 && cache.held == 1)

        var looks = (1 ... RowContentCache.looks).map { day -> RowContentCache.Look in
            var look = Self.look
            look.now = Date(timeIntervalSince1970: Double(day) * 86_400)
            return look
        }
        looks.insert(Self.look, at: 0)
        // The first look was asked longest ago: one look more than the cache keeps drops it, and only it.
        for look in looks.dropFirst() { #expect(asked(row, look: look) == 1) }
        #expect(cache.held == RowContentCache.looks)
        #expect(asked(row, look: looks[1]) == 0 && asked(row, look: looks[0]) == 1)
    }
}
