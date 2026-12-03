#if os(iOS)
import CmuxMobileDesign
import Foundation

/// One row of Home's list on the shared ``PagedList``: plain values, so the list redraws a row only
/// when its own value changed (a Chief that starts typing redraws its row and nothing else) and
/// never animates the whole list for one row's change (HOME-8, HOME-10). `Codable` so a windowed
/// model keeps rows away from the reader on disk (MEM-CAP).
struct HomeListItem: Identifiable, Equatable, Sendable, Codable {
    enum Kind: String, Equatable, Sendable, Codable {
        /// A conversation of the Mac's Home list.
        case row
        /// The open Cloud Chief (the phone's own session).
        case cloud
        /// Another of the account's Cloud Chiefs.
        case otherCloud
        /// The Mac Chief before the Mac's list arrives (the phone's own session).
        case macChief
    }

    var id: String
    var kind: Kind
    var title: String
    var subtitle: String?
    var preview: String = ""
    var stamp: String = ""
    var isUnread = false
    var isMuted = false
    var needsYou = false
    var isTyping = false
    var isPinned = false
    var avatar: String
    /// The row is the Mac Chief's own conversation.
    var isMacChief = false
    /// The Chief's agent id: a `chief` row's, or another Cloud Chief's.
    var chief: String?
    /// Another Cloud Chief's main conversation.
    var conversation: String?
    /// A session row's Chief has its conversation (Hide Alerts is offered).
    var hasConversation = false

    /// Where a tap goes.
    var route: HomeConversationRoute? {
        switch kind {
        case .row:
            isMacChief ? .chief(.mac) : .mac(MacConversationRoute(conversationID: id, chief: chief, title: title))
        case .cloud: .chief(.cloud)
        case .macChief: .chief(.mac)
        case .otherCloud:
            conversation.map { .cloud(CloudConversationRoute(conversationID: $0, title: title, chief: chief)) }
        }
    }

    /// The row's accessibility identifier, as Home's `List` rows had them.
    var identifier: String {
        switch kind {
        case .row: isMacChief ? "home.chief.mac" : "home.row.\(id)"
        case .cloud: "home.chief"
        case .macChief: "home.chief.mac"
        case .otherCloud: "home.chief.cloud.\(chief ?? id)"
        }
    }

    /// The trailing swipe actions a row offers (outermost first), as on base: a Mac row's Read or
    /// Unread then Pin or Unpin (``HomeRowSwipe``); a session row's Hide or Show Alerts.
    enum Swipe: Equatable { case markRead, markUnread, pin, unpin, alerts(hidden: Bool) }

    var swipes: [Swipe] {
        switch kind {
        case .row:
            HomeRowSwipe(isPinned: isPinned, isUnread: isUnread).actions.map {
                switch $0 {
                case .markRead: .markRead
                case .markUnread: .markUnread
                case .pin: .pin
                case .unpin: .unpin
                }
            }
        case .cloud, .macChief: hasConversation ? [.alerts(hidden: isMuted)] : []
        case .otherCloud: []
        }
    }
}

/// Home's rows, built once per change of what they show (verify/listperf/, `home-25-live`): a body
/// pass whose inputs did not change returns the items it built last, and a change rebuilds the item
/// of only the rows whose value changed (a Chief typing formats one time stamp and makes one tag,
/// not one per row).
@MainActor
final class HomeListItems {
    /// What every row reads besides its own row: a change rebuilds every row's item.
    struct RowContext: Equatable {
        /// The Chiefs, for each Chief row's tag after its name (``HomeChiefs``: the Mac's rule).
        var chiefs: HomeChiefs?
        /// Where a Chief runs on the Home Mac ("This Mac" in the Mac's words), the Mac's name.
        var macTag: String?
        /// The Mac Chief's own conversation, as its session holds it.
        var macChiefConversation: String?
        /// The Mac Chief's conversation as the Mac's list names it (before the session has it).
        var macChiefListID: String?
        var macAvatar: String = "C"
        /// The day the time stamps are relative to ("Yesterday", a weekday).
        var day: Date = .distantPast
        /// The locale the time stamps are written in.
        var locale = Locale.current.identifier
    }

    /// The phone's own Chief rows, placed among the Mac's unpinned rows by their newest message, as
    /// the Mac merges its owners.
    struct Extras: Equatable {
        /// The Mac Chief before the Mac's list arrives.
        var macChief: HomeListItem?
        var macChiefAt = Date.distantPast
        /// The open Cloud Chief.
        var cloud: HomeListItem?
        var cloudAt = Date.distantPast
        /// The account's other Cloud Chiefs, right after the open one (no message time is read for them).
        var otherClouds: [HomeListItem] = []
    }

    private var last: (list: Int, context: RowContext, extras: Extras, items: [HomeListItem])?
    private var built: [String: (row: MacHomeRow, item: HomeListItem)] = [:]
    private var builtContext: RowContext?
    /// Moves with every new item list (the source publishes on it).
    private(set) var revision = 0
    /// Row items built (tests: one per changed row, none for a pass with nothing new).
    private(set) var rowBuilds = 0

    init() {}

    /// Home's rows for `list` (whose ``MacHomeList/Memo/revision`` is `listRevision`).
    func items(_ list: MacHomeList, listRevision: Int, context: RowContext, extras: Extras) -> [HomeListItem] {
        if let last, last.list == listRevision, last.context == context, last.extras == extras { return last.items }
        if builtContext != context {
            built = [:]
            builtContext = context
        }
        var stamp: MessagesStamp?
        var next: [String: (row: MacHomeRow, item: HomeListItem)] = [:]
        next.reserveCapacity(list.rows.count)
        var items: [HomeListItem] = []
        items.reserveCapacity(list.rows.count + 2 + extras.otherClouds.count)
        var activity: [Date] = []
        activity.reserveCapacity(list.rows.count)
        for row in list.rows {
            if let held = built[row.id], held.row == row {
                next[row.id] = held
                items.append(held.item)
            } else {
                if stamp == nil { stamp = MessagesStamp(now: max(Date(), context.day)) }
                let item = Self.item(row, context: context, stamp: stamp ?? MessagesStamp())
                rowBuilds += 1
                next[row.id] = (row, item)
                items.append(item)
            }
            activity.append(row.isPinned ? .distantFuture : row.activityAt)
        }
        // Before the first unpinned row of the Mac's list older than it, as base placed them: a row
        // placed here is never a place for the next (it counts as pinned).
        func place(_ item: HomeListItem, at date: Date) {
            let index = activity.firstIndex { $0 < date } ?? items.endIndex
            items.insert(item, at: index)
            activity.insert(.distantFuture, at: index)
        }
        if let mac = extras.macChief { place(mac, at: extras.macChiefAt) }
        if let cloud = extras.cloud { place(cloud, at: extras.cloudAt) }
        if !extras.otherClouds.isEmpty {
            let after = items.firstIndex { $0.kind == .cloud }.map { $0 + 1 } ?? items.endIndex
            items.insert(contentsOf: extras.otherClouds, at: after)
        }
        built = next
        last = (listRevision, context, extras, items)
        revision &+= 1
        return items
    }

    /// A row of the Mac's list as Home draws it.
    static func item(_ row: MacHomeRow, context: RowContext, stamp: MessagesStamp) -> HomeListItem {
        let macChief = isMacChief(row.id, context: context)
        return HomeListItem(id: row.id, kind: .row, title: row.title,
                            subtitle: row.kind == .chief ? context.chiefs?.tag(for: row.id, macName: context.macTag) : nil,
                            preview: row.preview,
                            stamp: row.activityAt > .distantPast ? stamp.string(for: row.activityAt) : "",
                            isUnread: row.unreadCount > 0, isMuted: row.isMuted, isTyping: row.isWorking,
                            isPinned: row.isPinned, avatar: macChief ? context.macAvatar : homeInitials(row.title),
                            isMacChief: macChief, chief: row.chief)
    }

    /// The tag after a Chief's name, as the Mac's list draws it: "Main", then where it runs.
    static func chiefTag(main: Bool, place: String?) -> String? {
        let parts = [main ? String(localized: "Main") : nil, place].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    /// The Mac Chief's own conversation: the one its session holds, else the one the Mac's list names.
    static func isMacChief(_ id: String, context: RowContext) -> Bool {
        id == context.macChiefConversation || (context.macChiefConversation == nil && id == context.macChiefListID)
    }
}

/// Where Home's ``PagedListModel`` reads: the rows Home shows, a page at a time from the top, and each
/// change of them as ``PagedListChange``s (paging-design.md §3.4, PR 5). Today the rows are the Mac's
/// whole `home-inbox` read (``MacHomeFeed/rows``); when the Mac pages Home (`home-inbox {window}`), this
/// source asks for pages instead, and the screen does not change.
///
/// The model knows a prefix of the rows: the pages it read, top down. ``publish(_:)`` turns a new list
/// into the changes that take the model's prefix to the new list's: removes, the new rows where they go,
/// the fewest moves (the rows that kept their order stay), then new values in place. A row that moved to
/// the top is told as newest (so a reader deep in the list counts it). A row that left the prefix is
/// removed from the model and comes back with its page.
@MainActor
final class HomeRowsSource: PagedListSource {
    typealias Item = HomeListItem
    /// Rows per page.
    static let pageSize = 100

    let pageSize: Int
    /// The rows as the model has been told them (its prefix is the first ``known`` of them).
    private(set) var told: [HomeListItem]
    /// How many rows from the top the model holds (as ids, in memory or on disk).
    private(set) var known = 0
    /// The newest list published.
    private var latest: [HomeListItem]
    /// Where the changes go: the model's ``PagedListModel/receive(_:)``, called in line, so every
    /// change published before a frame is one apply (HOME-14) and none waits on a stream's hop.
    var deliver: (@MainActor ([PagedListChange<HomeListItem>]) -> Void)?
    private var cursors = 0
    /// Change batches told (tests).
    private(set) var batches = 0

    init(items: [HomeListItem], pageSize: Int = HomeRowsSource.pageSize) {
        self.pageSize = max(1, pageSize)
        told = items
        latest = items
    }

    /// The model is gone: nothing more is told.
    func finish() { deliver = nil }

    private func nextCursor() -> String? {
        guard known < told.count else { return nil }
        cursors += 1
        return "home.\(cursors)"
    }

    func firstPageNow() -> PagedListPage<HomeListItem>? {
        known = max(known, min(pageSize, told.count))
        return PagedListPage(items: Array(told.prefix(pageSize)), nextCursor: nextCursor())
    }

    func page(after cursor: String?) async throws -> PagedListPage<HomeListItem> {
        if cursor == nil {
            known = max(known, min(pageSize, told.count))
            return PagedListPage(items: Array(told.prefix(pageSize)), nextCursor: nextCursor())
        }
        let start = min(known, told.count)
        let page = Array(told[start ..< min(told.count, start + pageSize)])
        known = start + page.count
        return PagedListPage(items: page, nextCursor: nextCursor())
    }

    /// Home's rows now: the model is told the change.
    func publish(_ items: [HomeListItem]) {
        latest = items
        tell()
    }

    private func tell() {
        guard latest != told else { return }
        let target = Self.knownCount(told: told, known: known, latest: latest, pageSize: pageSize)
        let changes = Self.changes(from: Array(told.prefix(known)), to: Array(latest.prefix(target)))
        if !changes.isEmpty {
            guard let deliver else { return }
            deliver(changes)
            batches += 1
        }
        told = latest
        known = target
    }

    /// How many rows of `latest`, from the top, the model holds after it is told: a model that read
    /// every row follows the list to its end. Else every row it held stays (rows that arrive above push
    /// the boundary down, so the reader's rows never leave the list, SH-11), and the rows that came
    /// above the boundary join it; a row it held that moved far below (more than two pages past it) is
    /// removed and comes back with its page.
    static func knownCount(told: [HomeListItem], known: Int, latest: [HomeListItem], pageSize: Int) -> Int {
        if known >= told.count { return latest.count }
        let held = Set(told.prefix(known).map(\.id))
        let reach = min(latest.count, known + 2 * pageSize)
        var last = -1
        for index in 0 ..< reach where held.contains(latest[index].id) { last = index }
        return min(latest.count, max(known, last + 1))
    }

    /// The changes that take `old` to `new` (both newest first): removes, then each row of `new` in
    /// order (new rows inserted after the row above them, rows out of order moved there), then the
    /// new values of rows that changed. The rows in the longest run that kept their order don't move.
    static func changes(from old: [HomeListItem], to new: [HomeListItem]) -> [PagedListChange<HomeListItem>] {
        var oldIndex: [String: Int] = [:]
        oldIndex.reserveCapacity(old.count)
        for (index, item) in old.enumerated() { oldIndex[item.id] = index }
        var newIDs = Set<String>()
        newIDs.reserveCapacity(new.count)
        for item in new { newIDs.insert(item.id) }
        var changes: [PagedListChange<HomeListItem>] = []
        let removed = old.map(\.id).filter { !newIDs.contains($0) }
        // Same rows in the same order: only values changed (a Chief typing, a preview).
        if removed.isEmpty, old.count == new.count, zip(old, new).allSatisfy({ $0.id == $1.id }) {
            let edited = zip(old, new).compactMap { $0 == $1 ? nil : $1 }
            return edited.isEmpty ? [] : [.update(edited)]
        }
        if !removed.isEmpty { changes.append(.remove(removed)) }
        // The rows that stay where they are: the longest run of kept rows in their old order.
        let kept = new.enumerated().compactMap { index, item in oldIndex[item.id].map { (index, $0) } }
        let stays = Set(longestIncreasing(kept.map(\.1)).map { kept[$0].0 })
        var edited: [HomeListItem] = []
        var above: String?
        var inserting: [HomeListItem] = []
        var insertAfter: String?
        func flushInserts() {
            guard !inserting.isEmpty else { return }
            if let insertAfter { changes.append(.insert(inserting, after: insertAfter)) } else { changes.append(.newest(inserting)) }
            inserting = []
        }
        for (index, item) in new.enumerated() {
            if let at = oldIndex[item.id] {
                flushInserts()
                if !stays.contains(index) {
                    if above == nil {
                        // To the top: told as newest, so a reader away from the top counts it.
                        changes.append(.remove([item.id]))
                        changes.append(.newest([item]))
                    } else {
                        changes.append(.move(item.id, after: above))
                        if old[at] != item { edited.append(item) }
                    }
                } else if old[at] != item {
                    edited.append(item)
                }
            } else {
                if inserting.isEmpty { insertAfter = above }
                inserting.append(item)
            }
            above = item.id
        }
        flushInserts()
        if !edited.isEmpty { changes.append(.update(edited)) }
        return changes
    }

    /// The positions in `values` of a longest strictly increasing run (patience sorting, O(n log n)).
    static func longestIncreasing(_ values: [Int]) -> [Int] {
        guard !values.isEmpty else { return [] }
        var tails: [Int] = []
        var previous = [Int](repeating: -1, count: values.count)
        for (index, value) in values.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if values[tails[mid]] < value { low = mid + 1 } else { high = mid }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var run: [Int] = []
        var at = tails.last ?? -1
        while at >= 0 {
            run.append(at)
            at = previous[at]
        }
        return run.reversed()
    }
}

/// Home's rows on a ``PagedListModel`` that holds at most ``window`` rows in memory (MEM-CAP: the
/// rest are ids, their values on disk), and the source it reads (the model holds its source weakly).
/// A new list (another Mac's Home, a search typed or cleared) gets a new model: its rows are not
/// arrivals, and it opens at the top. So does a list that had no rows when its first rows come (the
/// kept rows read back after a launch, the Mac's first reply): they draw in the frame they come in,
/// not one turn later as arrivals. The source tells the model each change in line (no listener
/// task), so no change is lost and a burst is one apply. Made empty (a view's `@State` default is
/// made on every init of the view): the first ``model(for:items:)`` makes the model.
@MainActor
final class HomeRowsList {
    /// Rows held in memory at most (``PagedListMemory/window(_:)``; paging-design.md §6.7).
    /// 500, not 200: each window move costs a frame on a fast scroll (listperf home-5000 at 200:
    /// 31-34 ms/s hitching, at 500: 13-14, base 4-7), and a Home of up to 500 conversations never moves
    /// it (home-300: 0 hitches). 500 rows of plain values are well under a megabyte.
    static let window = 500

    /// What makes a list a new one.
    struct Key: Hashable {
        var macID: String?
        var query: String
        /// The Mac's list (kept or live) is in: before it, the list is the Mac Chief's stand-in row,
        /// and the Mac's rows replace it as a new list, drawn in the frame they come in.
        var macListIn = true
    }

    private(set) var key: Key?
    private(set) var source: HomeRowsSource?
    private(set) var model: PagedListModel<HomeListItem>?
    private let window: Int
    private let pageSize: Int
    /// Models made (tests: a list's first rows make one, a change of rows does not).
    private(set) var made = 0

    init(window: Int = HomeRowsList.window, pageSize: Int = HomeRowsSource.pageSize) {
        self.window = window
        self.pageSize = pageSize
    }

    /// The model for `key`, made anew (from `items`) when the key changed, or when the model has no
    /// rows and `items` has some.
    func model(for key: Key, items: @autoclosure () -> [HomeListItem]) -> PagedListModel<HomeListItem> {
        if key == self.key, let model, let source {
            if !source.told.isEmpty || model.total > 0 { return model }
            let rows = items()
            if rows.isEmpty { return model }
            return make(key, rows)
        }
        return make(key, items())
    }

    private func make(_ key: Key, _ items: [HomeListItem]) -> PagedListModel<HomeListItem> {
        self.key = key
        source?.finish()
        let source = HomeRowsSource(items: items, pageSize: pageSize)
        let model = PagedListModel(direction: .down, source: source, memory: .window(window))
        source.deliver = { [weak model] in model?.receive($0) }
        self.source = source
        self.model = model
        made += 1
        #if DEBUG
        HomeListProbeHook.shared.memory = { [weak model] in (model?.valuesInMemory ?? 0, model?.total ?? 0) }
        HomeListProbeHook.shared.hasMore = { [weak model] older in
            guard let model else { return false }
            return (older ? model.edge : model.newerEdge) != .end
        }
        #endif
        return model
    }

    /// Home's rows changed: the model is told.
    func publish(_ items: [HomeListItem]) {
        source?.publish(items)
    }
}
#endif
