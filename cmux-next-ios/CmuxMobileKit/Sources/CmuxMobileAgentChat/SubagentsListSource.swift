#if os(iOS)
import CmuxMobileDesign
import Foundation
import Observation

/// The Subagents list's rows (``SubagentsScreen``): a ``PagedListModel`` that keeps at most
/// ``window`` rows in memory (the rest are ids, their values on disk; MEM-CAP), and the source it
/// reads (the model holds its source weakly, so this keeps it). #72315 put the list on
/// `PagedList(items:)`, which held every row and rebuilt them all on each body pass.
@MainActor
final class SubagentsList {
    /// Rows held in memory at most (``PagedListMemory/window(_:)``).
    static let window = 120
    /// Rows per page: a session's subagents are on the phone, so the first page covers most lists.
    static let pageSize = 100
    let source: LiveRowsSource<SubagentsListItem>
    let model: PagedListModel<SubagentsListItem>

    init(rows: @escaping @MainActor () -> [SubagentsListItem], window: Int = SubagentsList.window,
         pageSize: Int = SubagentsList.pageSize) {
        source = LiveRowsSource(rows: rows, pageSize: pageSize)
        model = PagedListModel(direction: .down, source: source, memory: .window(window))
    }

    /// The store's subagents as the list's rows: each under its parent (``SubagentOrderMemo``),
    /// built once per change of the store, not per body pass.
    convenience init(store: AgentChatStore, window: Int = SubagentsList.window) {
        let order = SubagentOrderMemo()
        self.init(rows: { [unowned store] in SubagentsListItem.rows(order.ordered(store.subagents)) }, window: window)
    }

    /// Follows the subagents' changes (from the list's `.task`). The first page was on hand when the
    /// model was made (``LiveRowsSource/firstPageNow()``); a model without it reads it here.
    func run() async {
        if model.phase == .loading {
            async let follows: Void = model.listen()
            await model.loadFirst()
            await follows
        } else {
            await model.listen()
        }
    }
}

extension SubagentsListItem {
    /// The list's rows for subagents in the list's order.
    static func rows(_ ordered: [(agent: AgentSubagent, depth: Int)]) -> [SubagentsListItem] {
        ordered.enumerated().map { index, entry in
            let agent = entry.agent
            return SubagentsListItem(id: agent.id, name: agent.name, subtitle: subtitle(agent), state: agent.state,
                                     seconds: Int(agent.duration.rounded(.down)),
                                     depth: entry.depth, first: index == 0)
        }
    }

    static func subtitle(_ agent: AgentSubagent) -> String {
        let status = agent.state == .running ? (agent.action ?? "Working") : agent.state.label
        guard let task = agent.task, task != agent.name else { return status }
        return "\(status) · \(task)"
    }
}

/// A ``PagedListSource`` over rows the phone already holds in order (a store's), read a page at a
/// time, and each change to them while the list is open: one diff per observed change. The rows the
/// list has read are a run from the top; a change past them waits for its page. The same reading as
/// the tab-move sheet's `WorkspacePickerSource`, over any row.
@MainActor
final class LiveRowsSource<Row: Identifiable & Hashable & Codable & Sendable>: PagedListSource where Row.ID == String {
    typealias Item = Row
    /// Rows per page.
    static var pageSize: Int { 50 }
    private let rows: @MainActor () -> [Row]
    let pageSize: Int
    /// Where the last page ended: its last row's id and place (checked by id before it is used).
    private var lastPage: (id: String, index: Int)?
    /// The rows the list holds, in its order (ids only), and each one's hash (an edit changes it).
    private var listed = LiveRowsOrder()
    private var hashes: [String: Int] = [:]
    /// Every row the last look saw: one not among them is new. Nil before the first look.
    private var seen: Set<String>?
    private var watching = false
    /// Diffs made (tests: one per observed change, never one per body pass).
    private(set) var diffs = 0

    init(rows: @escaping @MainActor () -> [Row], pageSize: Int = LiveRowsSource.pageSize) {
        self.rows = rows
        self.pageSize = max(1, pageSize)
    }

    /// The first page, from the rows on hand: the screen's first frame draws it.
    func firstPageNow() -> PagedListPage<Row>? { read(after: nil) }

    func page(after cursor: String?) async throws -> PagedListPage<Row> {
        read(after: cursor)
    }

    private func read(after cursor: String?) -> PagedListPage<Row> {
        let all = rows()
        if seen == nil { seen = Set(all.map(\.id)) }
        var start = 0
        if let cursor {
            // A page goes on after the last row the list holds, not after the cursor it kept: a
            // diff takes the held rows past an unread one off the run's end (``diff()``), and they
            // must come back with this page.
            let after = listed.last ?? cursor
            if let lastPage, lastPage.id == after, all.indices.contains(lastPage.index), all[lastPage.index].id == after {
                start = lastPage.index + 1
            } else if let at = all.firstIndex(where: { $0.id == after }) {
                start = at + 1
            } else if let lastPage {
                // The row the last page ended on is gone: read on from where it was (rows read
                // twice are listed once).
                start = min(lastPage.index, all.count)
            }
        }
        let end = min(all.count, start + pageSize)
        let page = Array(all[start..<end])
        for row in page where !listed.contains(row.id) {
            listed.append(row.id)
            hashes[row.id] = row.hashValue
        }
        if let last = page.last { lastPage = (last.id, end - 1) }
        return PagedListPage(items: page, nextCursor: end < all.count ? page.last?.id : nil)
    }

    func changes() -> AsyncStream<[PagedListChange<Row>]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [PagedListChange<Row>].self)
        if seen == nil { seen = Set(rows().map(\.id)) }
        // The first look's diff is what changed since the rows were read (the first page is read
        // as the screen is made, a frame or more before its task follows the rows).
        watching = true
        watch(continuation)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in self?.watching = false }
        }
        return stream
    }

    private func watch(_ continuation: AsyncStream<[PagedListChange<Row>]>.Continuation) {
        guard watching else { return }
        // The diff's own read of the rows is what is observed, so each change builds them once
        // (reading them again only to observe built every row twice per change).
        let changes = withObservationTracking {
            diff()
        } onChange: { [weak self] in
            // Called before the change lands: look again once it has, later in this turn.
            Task { @MainActor [weak self] in
                guard let self, self.watching else { return }
                self.watch(continuation)
            }
        }
        if !changes.isEmpty { continuation.yield(changes) }
    }

    /// What changed for the rows the list holds since the last look, in the order the list applies
    /// it: rows gone; then, top to bottom, each row out of its place put back after the row before
    /// it (a new row the same way), and each edited row's new value. A row the list hasn't read ends
    /// the run: a held row past it is taken out (its page lists it again where it is), and a new row
    /// past it waits for its page.
    func diff() -> [PagedListChange<Row>] {
        diffs += 1
        let all = rows()
        let ids = Set(all.map(\.id))
        var changes: [PagedListChange<Row>] = []
        let gone = listed.all().filter { !ids.contains($0) }
        if !gone.isEmpty {
            changes.append(.remove(gone))
            for id in gone { forget(id) }
        }
        var prior: String?
        var past = false
        var leaving: [String] = []
        for row in all {
            let id = row.id
            if listed.contains(id) {
                if past {
                    leaving.append(id)
                    forget(id)
                    continue
                }
                if listed.before(id) != prior {
                    changes.append(prior.map { .insert([row], after: $0) } ?? .newest([row]))
                    listed.insert(id, after: prior)
                } else if hashes[id] != row.hashValue {
                    changes.append(.update([row]))
                }
                hashes[id] = row.hashValue
                prior = id
            } else if seen?.contains(id) == true {
                past = true
            } else if !past {
                changes.append(prior.map { .insert([row], after: $0) } ?? .newest([row]))
                listed.insert(id, after: prior)
                hashes[id] = row.hashValue
                prior = id
            }
        }
        if !leaving.isEmpty { changes.append(.remove(leaving)) }
        seen = ids
        return changes
    }

    private func forget(_ id: String) {
        listed.remove(id)
        hashes[id] = nil
    }
}

/// Ids in order with O(1) insert, move and remove (the source's copy of the list's order).
struct LiveRowsOrder {
    private var head: String?
    private var tail: String?
    private var next: [String: String] = [:]
    private var prev: [String: String] = [:]
    private var members: Set<String> = []

    func contains(_ id: String) -> Bool { members.contains(id) }
    func before(_ id: String) -> String? { prev[id] }
    /// The last id (nil: none).
    var last: String? { tail }

    func all() -> [String] {
        var out: [String] = []
        var cursor = head
        while let id = cursor {
            out.append(id)
            cursor = next[id]
        }
        return out
    }

    mutating func append(_ id: String) {
        insert(id, after: tail)
    }

    /// Puts `id` after `anchor` (nil: first), moving it if it is here.
    mutating func insert(_ id: String, after anchor: String?) {
        guard id != anchor else { return }
        remove(id)
        members.insert(id)
        let following = anchor.map { next[$0] } ?? head
        if let anchor { next[anchor] = id } else { head = id }
        prev[id] = anchor
        if let following {
            next[id] = following
            prev[following] = id
        } else {
            tail = id
        }
    }

    mutating func remove(_ id: String) {
        guard members.remove(id) != nil else { return }
        let before = prev.removeValue(forKey: id)
        let after = next.removeValue(forKey: id)
        if let before { next[before] = after } else { head = after }
        if let after { prev[after] = before } else { tail = before }
    }
}
#endif
