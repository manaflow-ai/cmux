#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

/// One row of the Workspaces list on ``PagedList``: an item of ``WorkspacesListModel`` with the
/// section it shows in. The whole row's input, so the list redraws exactly the rows whose value
/// changed, and `Codable`, so a windowed model can keep the rows away from the reader on disk
/// (MEM-CAP). A Mac's folded line carries its Mac and a version; its value (with the Mac and its
/// "last seen") stays in ``WorkspacesListFeed/foldLines``, one per Mac.
struct WorkspacesListEntry: Identifiable, Hashable, Codable, Sendable {
    enum Kind: Hashable, Codable, Sendable {
        case title(String)
        case asleep
        case group(WorkspaceGroupHeaderModel)
        case folder(WorkspaceFolderHeaderModel)
        case fold(macID: String, version: Int)
        case row(WorkspaceRowModel)
        case loading
    }

    let id: String
    /// The section it shows in (`needs`, `pinned`, `recent`, `fold.<mac>`, ...): consecutive rows
    /// with the same section are one ``PagedListSection``.
    let section: String
    let kind: Kind

    var isRow: Bool {
        if case .row = kind { return true }
        return false
    }

    /// The row's height shape (``PagedList/pagedHeightShape(_:)``): rows with the same icon kind and
    /// the same number of lines draw at the same height at a width and text size (the name line and
    /// the status line truncate, never wrap), so a row the list never showed takes the height its
    /// shape's first row measured. The old list's height cache keyed rows the same way (393692ec
    /// `WorkspacesHeightCache`). Nil at accessibility sizes (its lines may wrap there) and for every
    /// other item (titles, headers, a Mac's fold), which are measured each. The icon's kind is what
    /// the row draws: an icon that is neither a symbol on this phone nor an emoji draws none. A
    /// symbol keys by its name: symbols draw at their own heights (`hammer` 3.3 pt taller than
    /// `terminal` at Large, WorkspacesHeightShapeTests on fleet), and a workspace picks from a few.
    @MainActor func heightShape(_ size: UIContentSizeCategory) -> AnyHashable? {
        guard case let .row(model) = kind, !size.isAccessibilityCategory else { return nil }
        let icon = model.workspace.icon ?? ""
        let iconKind = icon.isEmpty ? "none"
            : WorkspaceSwatch.isSymbol(icon) ? "symbol.\(icon)" : (WorkspaceIcon.emoji(icon) != nil ? "emoji" : "none")
        let oneLine = !WorkspaceRow.showsStatusLine(model.workspace, status: model.status, macName: model.macName, compact: model.compact)
        return "row.\(iconKind)\(oneLine ? ".compact" : "")"
    }
}

/// Where the Workspaces list reads (``PagedListSource``): today, the whole list the Mac sends
/// (`list-workspaces`), as the phone models it (``WorkspacesListModel``), a page at a time. When the
/// Mac pages (`list-workspaces {window}`, paging-design.md §3.2) and the phone core's `paged_window`
/// lands, this is the one type that changes: its pages come from the Mac, the cursor and has-more
/// (`nextCursor`) are the Mac's, and ``publish(_:changed:)`` becomes the Mac's window edits.
///
/// The rows the list has read are always a run from the top of the current order: a change
/// (``publish(_:changed:)``) inserts, moves, redraws and removes inside that run, and a row past
/// it waits for its page (the picker's rule, ``WorkspacePickerSource``). A page reads on from the
/// run's last row, wherever a change left it.
@MainActor
final class WorkspacesListSource: PagedListSource {
    typealias Item = WorkspacesListEntry
    /// Rows per page: about three screens of rows at the default text size.
    static let pageSize = 40

    let pageSize: Int
    /// The whole list as the phone models it now, in order, and each row's place.
    private(set) var all: [WorkspacesListEntry] = []
    private var places: [String: Int] = [:]
    /// The rows the list holds, in its order (ids only), and each one's hash (a change changes it).
    private var listed = IDOrder()
    private var hashes: [String: Int] = [:]
    /// The list has read (a first page was asked for since the last restart).
    private var reading = false
    /// Which run of reads a cursor belongs to (a restart starts another: a page asked for by the
    /// model before it, still on its way, reads nothing), and the pages read in it. A cursor is
    /// `<generation>.<page>`, never a row's id: a row can end two pages (the model stops at a cursor
    /// it has seen), and the source reads on from the rows it holds whatever the cursor says.
    private var generation = 0
    private var pagesRead = 0
    /// The last page read was the list's last (the model's edge is the end): a row added after the
    /// rows held is appended, since no page will read it.
    private(set) var complete = false
    /// Rows whose hash a change computed, and changes made (tests: O(changed)).
    private(set) var rehashed = 0
    private(set) var published = 0

    init(pageSize: Int = WorkspacesListSource.pageSize) {
        self.pageSize = max(1, pageSize)
    }

    func firstPageNow() -> PagedListPage<WorkspacesListEntry>? { read(after: nil) }

    func page(after cursor: String?) async throws -> PagedListPage<WorkspacesListEntry> {
        #if DEBUG
        pageCalls += 1
        lastCursor = cursor
        #endif
        if removalPending {
            // After the model's pending apply (it was queued on the main queue before this).
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { done.resume() }
            }
            removalPending = false
        }
        return read(after: cursor)
    }

    /// A first page (no cursor) reads from the top; a later one from just past the run the list
    /// holds (the run is a prefix of the order, so its last row's place is where the next page
    /// starts, even after a change moved or removed the row the last page ended on).
    private func read(after cursor: String?) -> PagedListPage<WorkspacesListEntry> {
        if let cursor, !cursor.hasPrefix("\(generation).") {
            // A page the model before a restart asked for: the list it read is gone.
            return PagedListPage(items: [], nextCursor: nil)
        }
        reading = true
        var start = 0
        if cursor != nil, let last = listed.last, let at = places[last] {
            start = at + 1
        } else if cursor != nil {
            start = min(listed.count, all.count)
        }
        let end = min(all.count, start + pageSize)
        let rows = Array(all[start..<end])
        for row in rows where !listed.contains(row.id) {
            listed.append(row.id)
            hashes[row.id] = row.hashValue
        }
        pagesRead += 1
        let next = end < all.count ? "\(generation).\(pagesRead)" : nil
        complete = next == nil
        return PagedListPage(items: rows, nextCursor: next)
    }

    /// The list as the phone models it now. `changed`: the only rows whose value may differ from
    /// the last list (a patched model, ``WorkspacesListModel/patchedItems``), so only they are hashed
    /// again; nil compares every row. Returns the changes for the rows the list holds, in the order
    /// the list applies them.
    func publish(_ rows: [WorkspacesListEntry], changed: Set<String>? = nil) -> [PagedListChange<WorkspacesListEntry>] {
        published += 1
        all = rows
        places = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard reading else { return [] }
        return diff(changed: changed)
    }

    /// A patched model's rows changed in place, nothing moved, came or went (``WorkspacesListModel``
    /// `patchedItems` with no `patchedMoves`): the changed rows the list holds are redrawn, and
    /// nothing else is walked. Returns nil when a row named is not where the last list had it (the
    /// caller publishes the whole list then).
    func publishInPlace(_ rows: [WorkspacesListEntry]) -> [PagedListChange<WorkspacesListEntry>]? {
        for row in rows {
            guard let at = places[row.id], all.indices.contains(at), all[at].id == row.id,
                  all[at].section == row.section else { return nil }
        }
        var updates: [WorkspacesListEntry] = []
        published += 1
        for row in rows {
            guard let at = places[row.id] else { continue }
            all[at] = row
            guard listed.contains(row.id) else { continue }
            rehashed += 1
            let hash = row.hashValue
            if hashes[row.id] != hash {
                hashes[row.id] = hash
                updates.append(row)
            }
        }
        return updates.isEmpty ? [] : [.update(updates)]
    }

    /// What changed for the rows the list holds since the last look, as one walk down the new order:
    ///
    /// - rows gone are removed;
    /// - the held rows that kept their order among themselves (the longest such run) stay where they
    ///   are, and only the others are moved (each put after the row before it), so a row that moved
    ///   costs one change, not one per row it passed;
    /// - rows not held that now sit between held rows are inserted where they are: a new row, a row
    ///   from a page not read yet that moved up (into Needs You), a fold or group opened;
    /// - the rows after the last held row wait for their pages, unless the list was read to its end
    ///   (then they are inserted: no page will read them). When no held row is left, nothing is
    ///   inserted: the feed starts the list again from a first page.
    ///
    /// One case ends the run early: a few held rows (at most ``farMoveRows``) that moved more than a
    /// page of unread rows down, in a list not read to its end. They are taken out, and their page
    /// lists them again where they are, so a row that left the top for the bottom of a long list
    /// does not pull every row between in at once.
    private func diff(changed: Set<String>?) -> [PagedListChange<WorkspacesListEntry>] {
        var changes: [PagedListChange<WorkspacesListEntry>] = []
        let held = listed.all()
        let gone = held.filter { places[$0] == nil }
        if !gone.isEmpty {
            changes.append(.remove(gone))
            for id in gone { hashes[id] = nil }
        }
        let kept = held.filter { places[$0] != nil }
        var oldIndex: [String: Int] = [:]
        oldIndex.reserveCapacity(kept.count)
        for (index, id) in kept.enumerated() { oldIndex[id] = index }
        // The held rows in their new order, and the longest run of them still in their old order.
        let inNewOrder = kept.sorted { places[$0, default: 0] < places[$1, default: 0] }
        let staying = Self.longestIncreasing(inNewOrder.map { oldIndex[$0, default: 0] }).reduce(into: Set<String>()) {
            $0.insert(inNewOrder[$1])
        }

        // Past the last held row that stays: only rows past it can be cut (rows that moved).
        let lastStaying = staying.map { places[$0, default: 0] }.max() ?? -1

        var order: [String] = []
        order.reserveCapacity(kept.count)
        var prior: String?
        var gap: [WorkspacesListEntry] = []
        var visited = 0
        var cut = false
        var leaving: [String] = []
        // Rows put one after another since the last other change: one change, built once.
        var run: [WorkspacesListEntry] = []
        var runAfter: String?
        func endRun() {
            guard !run.isEmpty else { return }
            changes.append(runAfter.map { .insert(run, after: $0) } ?? .newest(run))
            run.removeAll(keepingCapacity: true)
        }
        func place(_ row: WorkspacesListEntry) {
            if run.isEmpty { runAfter = prior }
            run.append(row)
            hashes[row.id] = row.hashValue
            rehashed += 1
            prior = row.id
            order.append(row.id)
        }
        for row in all {
            let id = row.id
            guard oldIndex[id] != nil else {
                if !cut { gap.append(row) }
                continue
            }
            if !cut, !complete, prior != nil, gap.count > pageSize, kept.count - visited <= Self.farMoveRows,
               places[id, default: 0] > lastStaying {
                cut = true
            }
            if cut {
                leaving.append(id)
                hashes[id] = nil
                continue
            }
            visited += 1
            for waiting in gap { place(waiting) }
            gap.removeAll(keepingCapacity: true)
            guard staying.contains(id) else {
                place(row)
                continue
            }
            endRun()
            if changed?.contains(id) ?? true {
                let hash = row.hashValue
                rehashed += 1
                if hashes[id] != hash {
                    changes.append(.update([row]))
                    hashes[id] = hash
                }
            }
            prior = id
            order.append(id)
        }
        if !cut, complete, !order.isEmpty { for waiting in gap { place(waiting) } }
        endRun()
        if cut { complete = false }
        if !leaving.isEmpty {
            changes.append(.remove(leaving))
            removalPending = true
        }
        listed = IDOrder(order)
        return changes
    }

    /// The last change took held rows out (a far move): the model drops them on its next turn
    /// (``PagedListModel/receive(_:)`` applies once per main-queue turn). A page read before then
    /// could list them again here while the model, still holding them, skips them and then drops
    /// them: the next page waits for that turn first.
    private var removalPending = false

    /// Held rows that moved far down and are taken out rather than reached (``diff(changed:)``).
    static let farMoveRows = 3

    /// The indices of a longest strictly increasing subsequence of `values` (patience sorting,
    /// O(n log n)).
    static func longestIncreasing(_ values: [Int]) -> [Int] {
        var tails: [Int] = []
        var previous = [Int](repeating: -1, count: values.count)
        for (index, value) in values.enumerated() {
            var low = 0, high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if values[tails[mid]] < value { low = mid + 1 } else { high = mid }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var out: [Int] = []
        var cursor = tails.last ?? -1
        while cursor >= 0 {
            out.append(cursor)
            cursor = previous[cursor]
        }
        return out.reversed()
    }

    private func forget(_ id: String) {
        listed.remove(id)
        hashes[id] = nil
    }

    /// Forgets what the list read: the next read is a first page (a list that held nothing).
    func restart() {
        listed = IDOrder()
        hashes = [:]
        reading = false
        complete = false
        removalPending = false
        generation += 1
        pagesRead = 0
    }

    #if DEBUG
    private var pageCalls = 0
    private var lastCursor: String?
    var pagingState: String {
        "generation=\(generation) pages=\(pagesRead) pageCalls=\(pageCalls) lastCursor=\(lastCursor ?? "nil") "
            + "reading=\(reading) removalPending=\(removalPending)"
    }
    #endif

    /// The section row `id` is in, in the list the source has now.
    func section(of id: String) -> String? {
        guard let at = places[id], all.indices.contains(at) else { return nil }
        return all[at].section
    }

    /// The rows the list holds, in order (tests), and how many.
    var listedIDs: [String] { listed.all() }
    var heldCount: Int { listed.count }
    func holds(_ id: String) -> Bool { listed.contains(id) }

    /// Reads on until row `id` is among the rows held (Reveal in List, a row far down the list): the
    /// rows read, which go to the list after `after` (the run's last row before; nil: the run was
    /// empty). Nil when the list has no such row.
    func readThrough(_ id: String) -> (rows: [WorkspacesListEntry], after: String?)? {
        guard let target = places[id] else { return nil }
        guard !listed.contains(id) else { return ([], nil) }
        let after = listed.last
        let start = after.flatMap { places[$0] }.map { $0 + 1 } ?? 0
        guard target >= start else { return nil }
        let end = min(all.count, max(target + 1, start + pageSize))
        let rows = Array(all[start..<end])
        for row in rows where !listed.contains(row.id) {
            listed.append(row.id)
            hashes[row.id] = row.hashValue
        }
        complete = end >= all.count
        return (rows, after)
    }
}

/// One list of the Workspaces tab on ``PagedList``: a windowed ``PagedListModel`` over a
/// ``WorkspacesListSource``. The tab has two, the list and its search results (paging-design.md
/// §6.2: search is its own window, so clearing it gives back the list where it was).
@MainActor
final class WorkspacesListFeed {
    /// Rows kept in memory around the reader (paging-design.md §6.7: the window, at least 120).
    static let window = 200
    let source: WorkspacesListSource
    /// Made again when the list held nothing and rows come (a first load): the new model starts
    /// with the first page on hand, so the list draws its rows in its first frame.
    private(set) var model: PagedListModel<WorkspacesListEntry>
    private let window: Int
    /// Each Mac's folded line, the value a `.fold` entry draws (one per Mac).
    private(set) var foldLines: [String: WorkspaceFoldLineModel] = [:]
    private var foldVersions: [String: Int] = [:]
    /// The list model last published (its version), so a body pass with the same model does nothing.
    private var shownVersion: Int?
    private var shownStamp: Int?
    /// Changes handed to the model, and models made (tests).
    private(set) var changesSent = 0
    private(set) var models = 1

    init(window: Int = WorkspacesListFeed.window, pageSize: Int = WorkspacesListSource.pageSize) {
        source = WorkspacesListSource(pageSize: pageSize)
        self.window = window
        model = PagedListModel(direction: .down, source: source, memory: .window(window))
    }

    /// Shows `list`: its rows go to the source, and the source's changes to the model (applied
    /// once per run-loop turn, however many come). `stamp` names the list model's build (it moves
    /// when anything the model reads moves); the same stamp twice is one publish.
    func publish(_ list: WorkspacesListModel, stamp: Int) {
        guard stamp != shownStamp else { return }
        // A model patched from the one shown: only its patched items can have new values.
        let changed: Set<String>? = list.patchedFrom != nil && list.patchedFrom == shownVersion ? list.patchedItems : nil
        shownStamp = stamp
        shownVersion = list.version
        // Rows changed in place and nothing moved (a status, a title): only those rows are looked at,
        // not the whole list (O(changed), WS-9), unless one is not where the list had it.
        if let changed, list.patchedMoves.isEmpty, source.heldCount > 0,
           let inPlace = inPlaceEntries(list, changed), let changes = source.publishInPlace(inPlace) {
            send(changes)
            return
        }
        let rows = entries(list)
        if source.heldCount == 0, !rows.isEmpty {
            restart(rows)
            return
        }
        send(source.publish(rows, changed: changed))
        // Every row the list held went (another team, a filter): the rows there are now are read
        // from a first page, as on a first load.
        if source.heldCount == 0, !rows.isEmpty { restart(rows) }
    }

    /// The list held nothing (a first load, or every row had gone): `rows` are read as a first page,
    /// a page at a time, never all inserted at once; the new model has it on hand.
    private func restart(_ rows: [WorkspacesListEntry]) {
        source.restart()
        _ = source.publish(rows)
        model = PagedListModel(direction: .down, source: source, memory: .window(window))
        models += 1
    }

    private func send(_ changes: [PagedListChange<WorkspacesListEntry>]) {
        guard !changes.isEmpty else { return }
        changesSent += changes.count
        model.receive(changes)
        #if DEBUG
        noteApply()
        #endif
    }

    /// The patched rows of `list` as entries in the sections the source has them in; nil when one
    /// is not a workspace row or not in the list the source has.
    private func inPlaceEntries(_ list: WorkspacesListModel, _ changed: Set<String>) -> [WorkspacesListEntry]? {
        var rows: [WorkspacesListEntry] = []
        rows.reserveCapacity(changed.count)
        for id in changed {
            guard case .row(let row)? = list.items[id], let section = source.section(of: id) else { return nil }
            rows.append(WorkspacesListEntry(id: id, section: section, kind: .row(row)))
        }
        return rows
    }

    #if DEBUG
    /// The model's and the source's paging state (a hosted test's failure message).
    var pagingState: String {
        "phase=\(model.phase) edge=\(model.edge) newer=\(model.newerEdge) total=\(model.total) items=\(model.items.count) models=\(models) "
            + "source: held=\(source.heldCount) complete=\(source.complete) \(source.pagingState)"
    }

    private var applyNoted = false
    /// Tells the list rig once per list update (the model applies its changes once per run-loop
    /// turn; this runs right after, in the same turn's queue): applies per second, WS-9.
    private func noteApply() {
        guard !applyNoted else { return }
        applyNoted = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.applyNoted = false
                ListApplyProbe.shared.applied("workspaces")
            }
        }
    }
    #endif

    /// The list model's items, in order, with their sections.
    func entries(_ list: WorkspacesListModel) -> [WorkspacesListEntry] {
        var rows: [WorkspacesListEntry] = []
        rows.reserveCapacity(list.items.count)
        var folds: [String: WorkspaceFoldLineModel] = [:]
        var seen = Set<String>()
        for section in list.sections {
            for id in section.items where seen.insert(id).inserted {
                guard let item = list.items[id] else { continue }
                let kind: WorkspacesListEntry.Kind
                switch item {
                case .title(let text): kind = .title(text)
                case .asleep: kind = .asleep
                case .group(let header): kind = .group(header)
                case .folder(let header): kind = .folder(header)
                case .row(let row): kind = .row(row)
                case .loading: kind = .loading
                case .fold(let line):
                    let mac = line.fold.mac.id
                    folds[mac] = line
                    if foldLines[mac] != line { foldVersions[mac, default: 0] += 1 }
                    kind = .fold(macID: mac, version: foldVersions[mac, default: 0])
                }
                rows.append(WorkspacesListEntry(id: id, section: section.id, kind: kind))
            }
        }
        foldLines = folds
        return rows
    }

    /// The list item an entry draws.
    func item(_ entry: WorkspacesListEntry) -> WorkspacesListItem? {
        switch entry.kind {
        case .title(let text): .title(text)
        case .asleep: .asleep
        case .group(let header): .group(header)
        case .folder(let header): .folder(header)
        case .row(let row): .row(row)
        case .loading: .loading
        case .fold(let mac, _): foldLines[mac].map { .fold($0) }
        }
    }

    /// The rows the model holds, as the list's sections (one per run of rows of a section).
    static func sections(_ rows: [WorkspacesListEntry]) -> [PagedListSection<WorkspacesListEntry>] {
        PagedListSection.runs(of: rows, key: \.section)
    }

    /// The model's rows in their sections, built once per change of the rows the model shows: the
    /// page draws the list again on every store change (a busy Mac's every tick), and the model's
    /// rows change a main-queue turn later, so most draws see the rows the last one did. Building
    /// the runs copied every row each time: 2 to 4 ms a live tick on ws-500-live8 (profile
    /// 2026-12-03, step f5c61b29). The rows change only through an apply (`flushes`), a window that
    /// moved (its ends) or rows read in (the count).
    func sections(_ rows: [WorkspacesListEntry]) -> [PagedListSection<WorkspacesListEntry>] {
        let key = SectionsKey(model: ObjectIdentifier(model), flushes: model.flushes, count: rows.count,
                              first: rows.first?.id, last: rows.last?.id)
        if let cached = sectionsCache, cached.key == key { return cached.sections }
        let built = Self.sections(rows)
        sectionsCache = (key, built)
        sectionsBuilt += 1
        return built
    }

    private struct SectionsKey: Equatable {
        let model: ObjectIdentifier
        let flushes: Int
        let count: Int
        let first: String?
        let last: String?
    }
    private var sectionsCache: (key: SectionsKey, sections: [PagedListSection<WorkspacesListEntry>])?
    /// Section runs built (tests: once per change of the rows shown).
    private(set) var sectionsBuilt = 0

    /// Brings row `id` into the model's window, reading the pages down to it first (Reveal in
    /// List, a row the reader is far from). False when the list has no such row.
    @discardableResult
    func bringIntoWindow(_ id: String) -> Bool {
        guard let read = source.readThrough(id) else { return false }
        // The rows down to it are read as one change after the run's last row (a page the list did
        // not ask for); then the row becomes the one read, and the rebuild that change runs centers
        // the window on it, its value read back from disk if the window had left it. The library has
        // no focus call (lib request I7-1); this is the same move with what it exposes.
        var changes: [PagedListChange<WorkspacesListEntry>] = []
        if !read.rows.isEmpty {
            changes.append(read.after.map { .insert(read.rows, after: $0) } ?? .newest(read.rows))
        }
        model.reading(id)
        changes.append(.update([]))
        send(changes)
        return true
    }

    /// The row to scroll back to after a search: the list's first entry when it is at its top (its
    /// section title stays in view), else the reader rule's row: the first one whose middle is below
    /// the bars (`list`'s top inset; ``PagedListControl/frame(of:)`` measures from the bounds' top,
    /// which is under them). Nil when the list shows none of the window.
    func readingRow(_ control: PagedListControl<String>, list: UIScrollView?) -> String? {
        let top = list?.adjustedContentInset.top ?? 0
        if let list, list.contentOffset.y + top <= 0.5 { return model.items.first?.id }
        for entry in model.items where entry.isRow {
            if let frame = control.frame(of: entry.id), frame.midY > top { return entry.id }
        }
        return nil
    }
}
/// The Workspaces tab's two lists: the list itself and, while a search runs, its results (each a
/// ``WorkspacesListFeed`` with its own window). The list keeps its rows and the row being read
/// through a search; clearing the search scrolls back to that row (WS-5, WS-PAGE-29).
@MainActor
final class WorkspacesFeeds {
    /// Made when first shown (SwiftUI makes a view's `@State` value on every init of the view and
    /// keeps the first: the rest make no model or spill).
    private(set) lazy var main = WorkspacesListFeed()
    private(set) var search: WorkspacesListFeed?
    /// The list's row being read when the search started.
    private(set) var readBeforeSearch: String?

    /// The feed the list shows: the search's while a query is typed. `reading` names the row the list
    /// is on when a search starts (read then: the list still shows its own rows).
    func feed(searching: Bool, reading: @autoclosure () -> String?) -> WorkspacesListFeed {
        guard searching else { return main }
        if let search { return search }
        startSearch(reading: reading())
        return search ?? main
    }

    /// A search starts: a fresh results list, and the list's place (`reading`) kept.
    func startSearch(reading: String?) {
        guard search == nil else { return }
        readBeforeSearch = reading
        search = WorkspacesListFeed()
    }

    /// The search ended: its results go; returns the row to scroll the list back to.
    func endSearch() -> String? {
        search = nil
        defer { readBeforeSearch = nil }
        return readBeforeSearch
    }
}

/// One row of the Workspaces list as ``PagedList`` draws it: the item's content with the insets
/// the list's rows had, a row's background and its hairline from the text column.
struct WorkspacesEntryView: View {
    let item: WorkspacesListItem?
    let host: WorkspacesList
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let item {
            content(item)
                .overlay {
                    // Reveal Workspace in List's flash, for UI tests and the parity rig (the old list's
                    // `workspaces.revealed` fill).
                    if case let .row(model) = item, model.isRevealed {
                        Color.clear
                            .accessibilityElement()
                            .accessibilityIdentifier("workspaces.revealed")
                    }
                }
                .padding(Self.margins(item))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(item.isRow ? theme.colors.bg.color : Color.clear)
                .overlay(alignment: .bottom) {
                    if item.isRow {
                        // 1 pt, from the rows' text column to 16 pt from the trailing edge, as the
                        // plain list's separator was (measured on the iOS 26.5 simulator).
                        Rectangle()
                            .fill(Color(uiColor: .separator))
                            .frame(height: 1)
                            .padding(.leading, CmuxMobileListColumn.plain(typeSize).text)
                            .padding(.trailing, 16)
                            .accessibilityHidden(true)
                    }
                }
        }
    }

    @ViewBuilder private func content(_ item: WorkspacesListItem) -> some View {
        if case let .row(model) = item {
            // A concrete view, so a reused row cell updates its graph in place.
            WorkspaceListRow(model: model, host: host).equatable()
        } else {
            host.content(item)
        }
    }

    /// Each item's insets, as the SwiftUI list's row insets were.
    static func margins(_ item: WorkspacesListItem) -> EdgeInsets {
        switch item {
        case .row: EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 20)
        case .title: EdgeInsets(top: 14, leading: 0, bottom: 2, trailing: 20)
        case .group: EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 20)
        case .folder: EdgeInsets(top: 10, leading: 0, bottom: 2, trailing: 20)
        case .fold: EdgeInsets(top: 10, leading: 0, bottom: 4, trailing: 20)
        case .asleep: EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
        case .loading: EdgeInsets()
        }
    }
}

extension PagedList {
    /// Pull to refresh when the screen has a refresh (live only).
    func pagedRefreshIfLive(_ action: (() async -> Void)?) -> Self {
        guard let action else { return self }
        return pagedRefresh { await action() }
    }
}

private let theme = CmuxMobileTheme.standard
#endif
