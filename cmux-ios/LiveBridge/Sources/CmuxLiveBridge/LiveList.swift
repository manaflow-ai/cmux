import CmuxDomain

/// The rows behind one paged, live list: the bridge's whole answer to `PagedRepository`.
///
/// The old data plane keeps whole lists in memory and replaces them as they change. An adapter
/// maps and orders such a list and hands it to `replace(with:)`; this serves it 50 rows at a time
/// by an opaque cursor and turns every replacement into `ListChange`s (diffed by id) for whoever
/// follows `changes()`. Ids must be unique.
@MainActor
final class LiveList<Item: Identifiable & Equatable & Sendable> where Item.ID == String {
    private(set) var rows: [Item] = []
    private let pageSize = 50
    private var followers: [Int: AsyncStream<[ListChange<Item>]>.Continuation] = [:]
    private var nextFollower = 0

    deinit {
        for follower in followers.values { follower.finish() }
    }

    /// The page after `cursor`. A cursor names the row its page ended on and where that was, so
    /// the next page starts after that row wherever it is now, or where it was once it is gone.
    func page(after cursor: String?) -> Page<Item> {
        var start = 0
        if let cursor {
            let parts = cursor.split(separator: ":", maxSplits: 1)
            let position = parts.first.flatMap { Int($0) } ?? 0
            let id = parts.count == 2 ? String(parts[1]) : ""
            start = rows.firstIndex { $0.id == id }.map { $0 + 1 } ?? min(max(position, 0), rows.count)
        }
        let end = min(start + pageSize, rows.count)
        let items = Array(rows[start..<end])
        let next = end < rows.count ? items.last.map { "\(end):\($0.id)" } : nil
        return Page(items: items, nextCursor: next)
    }

    func changes() -> AsyncStream<[ListChange<Item>]> {
        let id = nextFollower
        nextFollower += 1
        return AsyncStream { continuation in
            followers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.followers[id] = nil }
            }
        }
    }

    /// The list is `next` now, newest first.
    func replace(with next: [Item]) {
        let old = rows
        rows = next
        guard !followers.isEmpty, old != next else { return }
        let changes = Self.changes(from: old, to: next)
        guard !changes.isEmpty else { return }
        for follower in followers.values { follower.yield(changes) }
    }

    /// What turns `old` into `new`: rows gone, rows that arrived (at the newest end), each row
    /// that is not where a reader holds it moved behind its new neighbor, then new values.
    static func changes(from old: [Item], to new: [Item]) -> [ListChange<Item>] {
        var before: [String: Item] = [:]
        before.reserveCapacity(old.count)
        for item in old { before[item.id] = item }
        let kept = Set(new.map(\.id))
        var changes: [ListChange<Item>] = []

        let gone = old.map(\.id).filter { !kept.contains($0) }
        if !gone.isEmpty { changes.append(.remove(gone)) }
        let arrived = new.filter { before[$0.id] == nil }
        if !arrived.isEmpty { changes.append(.newest(arrived)) }

        // The order a reader holds after those two: the arrivals on top, then the rows that stayed.
        var order = arrived.map(\.id) + old.map(\.id).filter { kept.contains($0) }
        guard order.count == new.count else {
            // Repeated ids: no row-by-row answer is right, so the reader gets the list again.
            return [.remove(old.map(\.id)), .newest(new)]
        }
        for (position, item) in new.enumerated() where order[position] != item.id {
            if let from = order[position...].firstIndex(of: item.id) { order.remove(at: from) }
            order.insert(item.id, at: position)
            changes.append(.move(item.id, after: position == 0 ? nil : new[position - 1].id))
        }

        let updated = new.filter { item in before[item.id].map { $0 != item } ?? false }
        if !updated.isEmpty { changes.append(.update(updated)) }
        return changes
    }
}
