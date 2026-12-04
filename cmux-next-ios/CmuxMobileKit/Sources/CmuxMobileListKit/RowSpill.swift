import Foundation

/// Rows a long list dropped from memory, kept in the shared list disk cache (``ListDiskCache``)
/// while the app runs, so scrolling back brings them back without holding them in RAM (Chrome's
/// Memory Saver, for list rows).
///
/// The spill is a stack of pages: a list evicts its oldest rows from the bottom of its window, so
/// each eviction is newer than every page already on disk, and scrolling back reads the newest page
/// first. A pop reads and deletes one page. Every read and write runs in order on one utility queue,
/// off the main thread; `pop` answers on that queue, after every push made before it. The newest
/// rows short of a page wait in memory (at most `pageSize - 1`) until the page fills.
///
/// It is a cache, not an archive: its pages are entries of one ``ListDiskQuota`` of the cache, so
/// the quota's cap bounds it, and the cache may evict its pages (least recently used first: the
/// oldest pages of the spill written longest ago), trim them on a memory warning or low disk, or
/// drop them all at sign-out. A pop skips a page that is gone and says how many rows went with it
/// (``Page/lostRows``), so its owner can keep its own count of the rows on disk; it answers empty
/// once none is left. It also holds at most `maxRows` rows: past that the oldest page is dropped,
/// the way the list dropped it before there was a spill.
///
/// Each spill has keys of its own (a fresh id in its prefix): two spills of one list, such as the
/// one a sign-in replaces and the one replacing it, never read, overwrite or delete each other's
/// pages, whatever order their queues run in.
public struct RowSpill<Row: Codable & Sendable>: Sendable {
    /// One pop: the newest page left, and the rows of the newer pages the cache had evicted.
    public struct Page: Sendable {
        /// The rows, newest first (empty: the spill is empty).
        public var rows: [Row]
        /// Rows of pages above it that were gone (evicted, trimmed), skipped by this pop.
        public var lostRows: Int
    }

    /// The cache the pages live in.
    public let cache: ListDiskCache
    /// The quota they count against.
    public let quota: ListDiskQuota
    /// The keys of this spill's pages start with it.
    public let keyPrefix: String
    /// Rows per page: one pop brings back this many.
    public let pageSize: Int
    /// The most rows kept on disk; older pages are deleted.
    public let maxRows: Int
    /// The folder its quota's pages are files in (tests and measurements; other lists' pages of the
    /// quota may share it).
    public var directory: URL { cache.directory(for: quota) }
    /// This spill (its owner compares it to know a pop belongs to the spill it still uses).
    public let id: UUID

    let queue: DispatchQueue
    /// The newest rows and the pages on disk (on `queue` only).
    private let stack: Stack

    // Read and written on the spill's queue only.
    private final class Stack: @unchecked Sendable {
        /// The newest rows, fewer than a page, held until a page fills: a list that evicts one row
        /// per event writes one entry per page, not a page rewrite per event.
        var rows: [Row] = []
        /// The pages' sequence numbers, oldest first.
        var pages: [Int] = []
        var next = 0
        /// The cache's epoch when the spill began (or was last reset): after a sign-out it writes nothing more.
        var epoch: Int

        init(epoch: Int) { self.epoch = epoch }
    }

    /// A spill under `keyPrefix` (and an id of its own) in `quota` of `cache`.
    public init(cache: ListDiskCache, quota: ListDiskQuota, keyPrefix: String, pageSize: Int = 100, maxRows: Int = 20_000) {
        precondition(pageSize > 0 && maxRows >= pageSize, "a spill holds at least one page")
        let id = UUID()
        self.id = id
        self.cache = cache
        self.quota = quota
        let base = keyPrefix.hasSuffix("/") ? keyPrefix : keyPrefix + "/"
        self.keyPrefix = base + id.uuidString + "/"
        self.pageSize = pageSize
        self.maxRows = maxRows
        stack = Stack(epoch: cache.epoch)
        queue = DispatchQueue(label: "dev.cmux.mobile.row-spill", qos: .utility)
    }

    /// A spill in a cache of its own in `directory` (tests and measurements).
    public init(directory: URL, pageSize: Int = 100, maxRows: Int = 20_000) {
        // Its quota holds the whole cache: a test's spill is bound by the 200 MB total, not by `.other`'s share.
        self.init(cache: ListDiskCache(directory: directory, caps: [.other: ListDiskCache.totalCapBytes]), quota: .other,
                  keyPrefix: "rowspill", pageSize: pageSize, maxRows: maxRows)
    }

    /// A spill for one list (`name`, "feed") of one owner (`scope`: an account, a chat) in `quota` of
    /// the app's list cache, for this run of the app only: its keys are under the cache's
    /// ``ListDiskCache/perRunKeyPrefix``, so what a killed app left is deleted when the next run first
    /// uses the cache, and never counts against the quota after.
    public static func forThisRun(_ name: String, scope: String, quota: ListDiskQuota, cache: ListDiskCache = .standard,
                                  pageSize: Int = 100, maxRows: Int = 20_000) -> RowSpill {
        RowSpill(cache: cache, quota: quota, keyPrefix: ListDiskCache.perRunKeyPrefix + "rowspill.\(name)/\(scope)",
                 pageSize: pageSize, maxRows: maxRows)
    }

    /// Deletes the spill without waiting (its owner is going away). Writes queued before it run first.
    public func discard() {
        let stack = stack, cache = cache, quota = quota, prefix = keyPrefix
        queue.async {
            stack.rows = []
            stack.pages = []
            cache.removeAll(in: quota, keyPrefix: prefix)
        }
    }

    /// Keeps `rows` (newest first, all older than what the list still holds) on disk.
    /// Returns at once; the write happens on the spill's queue.
    public func push(_ rows: [Row]) {
        guard !rows.isEmpty else { return }
        queue.async { write(rows) }
    }

    /// Takes the newest page off disk (newest first), or nothing when the spill is empty.
    public func pop() async -> [Row] {
        await popPage().rows
    }

    /// Takes the newest page off disk, with the rows of the evicted pages it skipped.
    public func popPage() async -> Page {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: read()) }
        }
    }

    /// Deletes every spilled row (sign-out, a new session of the list). Returns at once: it runs on
    /// the spill's queue after the writes already queued, so none lands after it.
    public func reset() {
        let stack = stack, cache = cache, quota = quota, prefix = keyPrefix
        queue.async {
            stack.rows = []
            stack.pages = []
            cache.removeAll(in: quota, keyPrefix: prefix)
            stack.epoch = cache.epoch
        }
    }

    /// Returns once every push made before it is written (tests and measurements).
    public func flush() {
        queue.sync {}
    }

    /// The rows short of a page that wait in memory, newest first (tests and measurements).
    public func rowsInMemory() -> [Row] {
        queue.sync { stack.rows }
    }

    /// How many rows are kept, in memory and on disk (tests and measurements; reads every page).
    public func storedCount() -> Int {
        queue.sync { stack.rows.count + stack.pages.reduce(0) { $0 + (load($1)?.count ?? 0) } }
    }

    /// Pages on disk (tests and measurements).
    public func storedPages() -> Int {
        queue.sync { stack.pages.filter { cache.contains(key($0), quota: quota) }.count }
    }

    // MARK: On the queue

    private func key(_ sequence: Int) -> String {
        keyPrefix + String(format: "%012d", sequence)
    }

    private func load(_ sequence: Int) -> [Row]? {
        guard let data = cache.read(key(sequence), quota: quota) else { return nil }
        return try? JSONDecoder().decode([Row].self, from: data)
    }

    /// `rows` are newer than every row held: they go on top. Whole pages go to disk, oldest
    /// first; fewer than a page stay in memory until more arrive.
    private func write(_ rows: [Row]) {
        // Newest first: the new rows sit above the ones waiting.
        let pending = rows + stack.rows
        let whole = pending.count / pageSize * pageSize
        stack.rows = Array(pending.prefix(pending.count - whole))
        guard whole > 0 else { return }
        // The oldest rows fill the lower pages.
        var end = pending.count
        while end > pending.count - whole {
            let start = end - pageSize
            // JSON, not a property list: rows carry JSON nulls (tool output) a plist cannot hold.
            if let data = try? JSONEncoder().encode(Array(pending[start..<end])) {
                let sequence = stack.next
                stack.next += 1
                // A page the cache refuses (a sign-out since, an entry over its quota) is a page it
                // evicted at once: still counted, so a pop reports its rows lost.
                cache.write(data, key: key(sequence), quota: quota, epoch: stack.epoch)
                stack.pages.append(sequence)
            }
            end = start
        }
        // Past the cap the oldest pages go, as the list dropped rows before there was a spill.
        let maxPages = max(1, maxRows / pageSize)
        if stack.pages.count > maxPages {
            for sequence in stack.pages.prefix(stack.pages.count - maxPages) { cache.remove(key(sequence), quota: quota) }
            stack.pages.removeFirst(stack.pages.count - maxPages)
        }
    }

    private func read() -> Page {
        if !stack.rows.isEmpty {
            defer { stack.rows = [] }
            return Page(rows: stack.rows, lostRows: 0)
        }
        // A page the cache evicted is skipped (each held `pageSize` rows): the next one down is the
        // newest left.
        var lost = 0
        while let top = stack.pages.popLast() {
            let rows = load(top)
            cache.remove(key(top), quota: quota)
            if let rows { return Page(rows: rows, lostRows: lost) }
            lost += pageSize
        }
        return Page(rows: [], lostRows: lost)
    }
}
