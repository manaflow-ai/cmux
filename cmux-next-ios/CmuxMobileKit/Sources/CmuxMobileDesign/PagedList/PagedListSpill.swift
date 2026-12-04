import CmuxMobileListKit
import Foundation

/// Where a bounded ``PagedListModel`` keeps the rows it holds out of memory (verify/paged-list.md,
/// "Memory"): the window-spill quota of the shared list disk cache (``ListDiskCache``,
/// ``ListDiskQuota/windowSpill``, 32 MB for every list together, this run only). Rows are written in
/// chunks of at most ``chunkRows`` (one cache entry each) and read back by an index in memory (id →
/// chunk, slot; a few dozen bytes a row). A chunk goes when none of its rows is live any more, and one
/// left at most half live is compacted (its live rows written again into a new chunk), so dead rows
/// never hold the quota. The cache may evict a chunk (least recently used first) or trim it on a
/// memory warning or low disk: its rows then read back as missing, and the model drops them
/// (``PagedListModel/lostRows``). All work runs in order on one serial queue, off the main thread: a
/// write queued before a read is seen by it. The spill's entries go with it.
final class PagedListSpill<Item: Codable & Sendable & Identifiable>: @unchecked Sendable where Item.ID: Sendable & Hashable {
    /// Rows per cache entry: a read decodes the whole chunk of the rows it wants.
    static var chunkRows: Int { 64 }

    private struct Slot {
        var chunk: Int
        var index: Int
    }

    private let queue = DispatchQueue(label: "cmux.pagedlist.spill", qos: .utility)
    private let cache: ListDiskCache
    private let prefix = "pagedlist/\(UUID().uuidString)/"
    // Everything below is touched only on `queue`.
    private var slots: [Item.ID: Slot] = [:]
    /// Live rows, rows written and bytes of each chunk on disk.
    private var live: [Int: Int] = [:]
    private var written: [Int: Int] = [:]
    private var chunkBytes: [Int: Int] = [:]
    /// Chunks left at most half live, compacted at the end of the operation that left them so.
    private var sparse: Set<Int> = []
    private var nextChunk = 0
    /// Rows that could not be encoded, that the cache refused alone, or that a sign-out keeps off the
    /// disk: kept here instead.
    private var overflow: [Item.ID: Item] = [:]
    /// The cache's epoch when the spill was made or last emptied: a spill made before a sign-out
    /// writes nothing after it (its rows stay in memory, as with no spill) until it is emptied.
    private var epoch: Int
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(cache: ListDiskCache = .standard) {
        self.cache = cache
        epoch = cache.epoch
    }

    deinit {
        let cache = cache, prefix = prefix
        queue.async { cache.removeAll(in: .windowSpill, keyPrefix: prefix) }
    }

    /// Writes `items` (a row written again replaces its old record).
    func write(_ items: [Item]) {
        guard !items.isEmpty else { return }
        queue.async { [self] in
            var start = 0
            while start < items.count {
                let end = min(items.count, start + Self.chunkRows)
                store(Array(items[start..<end]))
                start = end
            }
            compactSparse()
        }
    }

    func remove(_ ids: [Item.ID]) {
        guard !ids.isEmpty else { return }
        queue.async { [self] in
            for id in ids { drop(id) }
            compactSparse()
        }
    }

    func removeAll() {
        queue.async { [self] in
            overflow.removeAll()
            slots.removeAll()
            live.removeAll()
            written.removeAll()
            chunkBytes.removeAll()
            sparse.removeAll()
            cache.removeAll(in: .windowSpill, keyPrefix: prefix)
            // Emptied: a spill that outlived a sign-out writes to the new store from now on.
            epoch = cache.epoch
        }
    }

    /// Reads `ids` back; `done` runs on the main actor with the rows found (a row never written,
    /// removed since, or evicted by the cache is absent).
    func read(_ ids: [Item.ID], done: @escaping @MainActor @Sendable ([Item.ID: Item]) -> Void) {
        queue.async { [self] in
            var found: [Item.ID: Item] = [:]
            found.reserveCapacity(ids.count)
            var wanted: [Int: [(Item.ID, Int)]] = [:]
            for id in ids {
                if let item = overflow[id] {
                    found[id] = item
                } else if let slot = slots[id] {
                    wanted[slot.chunk, default: []].append((id, slot.index))
                }
            }
            for (chunk, rows) in wanted {
                guard let items = load(chunk) else { continue }
                for (id, index) in rows where index < items.count && items[index].id == id {
                    found[id] = items[index]
                }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(found) } }
        }
    }

    /// Rows on disk and in the overflow, and the bytes of the spill's chunks (the lab and the bench).
    func stats(_ done: @escaping @MainActor @Sendable (_ onDisk: Int, _ inOverflow: Int, _ fileBytes: Int) -> Void) {
        queue.async { [self] in
            let counts = (slots.count, overflow.count, chunkBytes.values.reduce(0, +))
            DispatchQueue.main.async { MainActor.assumeIsolated { done(counts.0, counts.1, counts.2) } }
        }
    }

    // MARK: On the queue

    private func key(_ chunk: Int) -> String { prefix + String(chunk) }

    private func load(_ chunk: Int) -> [Item]? {
        guard let data = cache.read(key(chunk), quota: .windowSpill) else { return nil }
        return try? decoder.decode([Item].self, from: data)
    }

    /// Writes `items` as one chunk; a chunk the cache refuses is written a row at a time, and a row
    /// it refuses alone stays in memory.
    private func store(_ items: [Item]) {
        if epoch != cache.epoch {
            // Signed out since the spill began: nothing of the account before goes to the new store.
            items.forEach { keep($0) }
            return
        }
        guard let data = try? encoder.encode(items) else {
            if items.count > 1 { items.forEach { store([$0]) } } else if let item = items.first { keep(item) }
            return
        }
        let chunk = nextChunk
        nextChunk += 1
        guard cache.write(data, key: key(chunk), quota: .windowSpill, epoch: epoch) else {
            if items.count > 1 { items.forEach { store([$0]) } } else if let item = items.first { keep(item) }
            return
        }
        for (index, item) in items.enumerated() {
            drop(item.id)
            slots[item.id] = Slot(chunk: chunk, index: index)
        }
        live[chunk] = items.count
        written[chunk] = items.count
        chunkBytes[chunk] = data.count
    }

    private func keep(_ item: Item) {
        drop(item.id)
        overflow[item.id] = item
    }

    /// Forgets where `id` was; a chunk left with no live row leaves the cache, and one left at most
    /// half live waits for ``compactSparse()``.
    private func drop(_ id: Item.ID) {
        overflow[id] = nil
        guard let old = slots.removeValue(forKey: id) else { return }
        let left = (live[old.chunk] ?? 1) - 1
        if left > 0 {
            live[old.chunk] = left
            if left * 2 <= (written[old.chunk] ?? 0) { sparse.insert(old.chunk) }
        } else {
            live[old.chunk] = nil
            written[old.chunk] = nil
            chunkBytes[old.chunk] = nil
            sparse.remove(old.chunk)
            cache.remove(key(old.chunk), quota: .windowSpill)
        }
    }

    /// Writes the live rows of each chunk left at most half live into a new chunk (the old one goes
    /// with its last live row). A chunk the cache no longer has loses its rows: they read back as lost.
    private func compactSparse() {
        while let chunk = sparse.popFirst() {
            guard live[chunk] != nil else { continue }
            let rows = load(chunk) ?? []
            let kept = rows.enumerated().filter { index, item in
                guard let slot = slots[item.id] else { return false }
                return slot.chunk == chunk && slot.index == index
            }.map(\.element)
            if kept.isEmpty {
                for (id, slot) in slots where slot.chunk == chunk { drop(id) }
            } else {
                store(kept)
            }
            // Rows the new chunk did not take (the cache refused it) stay where they were.
            sparse.remove(chunk)
        }
    }
}
