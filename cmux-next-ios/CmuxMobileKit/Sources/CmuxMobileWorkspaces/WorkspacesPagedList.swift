#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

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
}

/// Where the Workspaces list reads (``PagedListSource``): today, the whole list the Mac sends
/// (`list-workspaces`), as the phone models it (``WorkspacesListModel``), a page at a time. When the
/// Mac pages (`list-workspaces {window}`, paging-design.md §3.2) and the phone core's `paged_window`
/// lands, this is the one type that changes: its pages come from the Mac.
///
/// The rows the list has read are always a run from the top of the current order: a change
/// (``publish(_:changed:)``) inserts, moves, redraws and removes inside that run, and a row past
/// it waits for its page (the picker's rule, ``WorkspacePickerSource``).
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
    /// Every row the last look saw: one not among them is new. Nil before the first read.
    private var seen: Set<String>?
    /// Where the last page ended: its last row's id and place.
    private var lastPage: (id: String, index: Int)?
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

    func page(after cursor: String?) async throws -> PagedListPage<WorkspacesListEntry> { read(after: cursor) }

    private func read(after cursor: String?) -> PagedListPage<WorkspacesListEntry> {
        if seen == nil { seen = Set(places.keys) }
        var start = 0
        if let cursor {
            if let lastPage, lastPage.id == cursor, all.indices.contains(lastPage.index), all[lastPage.index].id == cursor {
                start = lastPage.index + 1
            } else if let at = places[cursor] {
                start = at + 1
            } else if let lastPage {
                // The row the last page ended on is gone: read on from where it was.
                start = min(lastPage.index, all.count)
            }
        }
        let end = min(all.count, start + pageSize)
        let rows = Array(all[start..<end])
        for row in rows where !listed.contains(row.id) {
            listed.append(row.id)
            hashes[row.id] = row.hashValue
        }
        if let last = rows.last { lastPage = (last.id, end - 1) }
        let next = end < all.count ? rows.last?.id : nil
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
        guard seen != nil else { return [] }
        return diff(changed: changed)
    }

    /// What changed for the rows the list holds since the last look: rows gone; then, top to
    /// bottom, each row out of its place put after the row before it (a new row the same way), and
    /// each changed row's new value. A row the list hasn't read ends the run: a held row past it is
    /// taken out (its page lists it again where it is), and a new row past it waits for its page.
    private func diff(changed: Set<String>?) -> [PagedListChange<WorkspacesListEntry>] {
        var changes: [PagedListChange<WorkspacesListEntry>] = []
        let gone = listed.all().filter { places[$0] == nil }
        if !gone.isEmpty {
            changes.append(.remove(gone))
            for id in gone { forget(id) }
        }
        var prior: String?
        var past = false
        var leaving: [String] = []
        // Held rows not met yet: once all are placed, a new row is past the run (unless complete).
        var remaining = listed.count
        for row in all {
            let id = row.id
            if remaining == 0, !complete { past = true }
            if listed.contains(id) {
                remaining -= 1
                if past {
                    leaving.append(id)
                    forget(id)
                    continue
                }
                if listed.before(id) != prior {
                    changes.append(prior.map { .insert([row], after: $0) } ?? .newest([row]))
                    listed.insert(id, after: prior)
                    hashes[id] = row.hashValue
                    rehashed += 1
                } else if changed?.contains(id) ?? true {
                    let hash = row.hashValue
                    rehashed += 1
                    if hashes[id] != hash {
                        changes.append(.update([row]))
                        hashes[id] = hash
                    }
                }
                prior = id
            } else if seen?.contains(id) == true {
                past = true
            } else if !past {
                changes.append(prior.map { .insert([row], after: $0) } ?? .newest([row]))
                listed.insert(id, after: prior)
                hashes[id] = row.hashValue
                rehashed += 1
                prior = id
            }
        }
        if !leaving.isEmpty { changes.append(.remove(leaving)) }
        seen = Set(places.keys)
        return changes
    }

    private func forget(_ id: String) {
        listed.remove(id)
        hashes[id] = nil
    }

    /// Forgets what the list read: the next read is a first page (a list that held nothing).
    func restart() {
        listed = IDOrder()
        hashes = [:]
        seen = nil
        lastPage = nil
        complete = false
    }

    /// The rows the list holds, in order (tests), and how many.
    var listedIDs: [String] { listed.all() }
    var heldCount: Int { listed.count }
    func holds(_ id: String) -> Bool { listed.contains(id) }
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
        let rows = entries(list)
        if source.heldCount == 0, !rows.isEmpty {
            // The list held nothing (a first load, or every row had gone): these rows are read as a
            // first page, a page at a time, never all inserted at once; the new model has it on hand.
            source.restart()
            _ = source.publish(rows)
            model = PagedListModel(direction: .down, source: source, memory: .window(window))
            models += 1
            return
        }
        let changes = source.publish(rows, changed: changed)
        if !changes.isEmpty {
            changesSent += changes.count
            model.receive(changes)
            #if DEBUG
            noteApply()
            #endif
        }
    }

    #if DEBUG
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

    /// Brings row `id` into the model's window, reading the pages down to it first (Reveal in
    /// List, a row the reader is far from). False when the list has no such row.
    func bringIntoWindow(_ id: String) async -> Bool {
        guard source.all.contains(where: { $0.id == id }) else { return false }
        var reads = 0
        while !source.holds(id), model.edge == .more, reads < 200 {
            await model.loadMore()
            reads += 1
        }
        // The list's own reader rule, through the model's public API: the row becomes the one read,
        // and the next rebuild (a change applied, here an empty one) centers the window on it, its
        // value read back from disk if the window had left it. The library has no focus call
        // (lib request I7-1); this is the same move with what it exposes.
        model.reading(id)
        model.receive([.update([])])
        return true
    }

    /// The row the reader is on now: the list's own reading row when its probe has one (the rule the
    /// list keeps still by), else the first row of the window whose bottom is below the list's top
    /// edge. Nil when the list shows none of the window.
    func readingRow(_ control: PagedListControl<String>, probe: PagedListProbe? = nil) -> String? {
        if let id = probe?.readingID?.base as? String, source.holds(id) { return id }
        for entry in model.items where entry.isRow {
            if let frame = control.frame(of: entry.id), frame.maxY > 0 { return entry.id }
        }
        return nil
    }
}
/// The Workspaces tab's two lists: the list itself and, while a search runs, its results (each a
/// ``WorkspacesListFeed`` with its own window). The list keeps its rows and the row being read
/// through a search; clearing the search scrolls back to that row (WS-5, WS-PAGE-29).
@MainActor
final class WorkspacesFeeds {
    let main = WorkspacesListFeed()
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
                            .padding(.trailing, CmuxMobileListRowMetrics.separatorTrailing)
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
        case .row: CmuxMobileListRowMetrics.insets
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
