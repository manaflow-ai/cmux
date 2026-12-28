import Foundation

/// Rows a long list dropped from memory, kept on disk while the app runs so scrolling back
/// brings them back without holding them in RAM (Chrome's Memory Saver, for list rows).
///
/// The spill is a stack of page files: a list evicts its oldest rows from the bottom of its
/// window, so each eviction is newer than every page already on disk, and scrolling back reads
/// the newest page first. A pop reads and deletes one page. Every read and write runs in order on one utility queue, off
/// the main thread; `pop` answers on that queue, after every push made before it. The newest
/// rows short of a page wait in memory (at most `pageSize - 1`) until the page fills.
///
/// It is a cache, not an archive: it lives under Caches (the system may purge it), every
/// spill starts empty (`reset`), and it holds at most `maxRows` rows: past that the oldest
/// page is dropped, the way the list dropped it before there was a spill.
public struct RowSpill<Row: Codable & Sendable>: Sendable {
    public let directory: URL
    /// Rows per page file: one pop brings back this many.
    public let pageSize: Int
    /// The most rows kept on disk; older pages are deleted.
    public let maxRows: Int

    let queue: DispatchQueue
    /// The newest rows, fewer than a page, held until a page fills (on `queue` only): a list
    /// that evicts one row per event writes a file per page, not a page rewrite per event.
    private let tail = Tail()

    private final class Tail: @unchecked Sendable {
        // Read and written on the spill's queue only.
        var rows: [Row] = []
    }

    public init(directory: URL, pageSize: Int = 100, maxRows: Int = 20_000) {
        precondition(pageSize > 0 && maxRows >= pageSize, "a spill holds at least one page")
        self.directory = directory
        self.pageSize = pageSize
        self.maxRows = maxRows
        queue = DispatchQueue(label: "dev.cmux.mobile.row-spill.\(directory.lastPathComponent)", qos: .utility)
    }

    /// The spill for one list under Caches: `name` is the list ("feed"), `scope` its owner
    /// (an account or a chat id), sanitized into a folder name.
    public static func inCaches(_ name: String, scope: String, pageSize: Int = 100, maxRows: Int = 20_000) -> RowSpill {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let safe = scope.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? String($0) : "_" }.joined()
        let directory = base.appending(path: "RowSpill", directoryHint: .isDirectory)
            .appending(path: name, directoryHint: .isDirectory)
            .appending(path: safe.isEmpty ? "default" : safe, directoryHint: .isDirectory)
        return RowSpill(directory: directory, pageSize: pageSize, maxRows: maxRows)
    }

    /// A spill for one owner that lives only for this run of the app: under
    /// Caches/RowSpill/`name`/<this run>/`scope`. The first one of a run deletes the folders
    /// earlier runs left (a killed app never deleted its spills); this run's folder is never
    /// among them.
    @MainActor
    public static func forThisRun(_ name: String, scope: String, pageSize: Int = 100, maxRows: Int = 20_000) -> RowSpill {
        let root = inCaches(name, scope: RowSpillRun.id).directory
        if RowSpillRun.purged.insert(name).inserted {
            let parent = root.deletingLastPathComponent()
            let current = root.lastPathComponent
            DispatchQueue.global(qos: .utility).async {
                let runs = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
                for run in runs where run.lastPathComponent != current { try? FileManager.default.removeItem(at: run) }
            }
        }
        let safe = scope.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? String($0) : "_" }.joined()
        return RowSpill(directory: root.appending(path: safe, directoryHint: .isDirectory), pageSize: pageSize, maxRows: maxRows)
    }

    /// Deletes the spill without waiting (its owner is going away). Writes queued before it
    /// run first.
    public func discard() {
        let directory = directory, tail = tail
        queue.async {
            tail.rows = []
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Keeps `rows` (newest first, all older than what the list still holds) on disk.
    /// Returns at once; the write happens on the spill's queue.
    public func push(_ rows: [Row]) {
        guard !rows.isEmpty else { return }
        queue.async { write(rows) }
    }

    /// Takes the newest page off disk (newest first), or nothing when the spill is empty.
    ///
    /// A reader is waiting for it (they scrolled to the rows held): the read runs at their priority,
    /// and so do the writes queued ahead of it. At the queue's own (utility) a busy device left a
    /// fling standing at the list's end for over a second (the chat scroll bench, 600 turns).
    public func pop() async -> [Row] {
        await withCheckedContinuation { continuation in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { continuation.resume(returning: read()) }
        }
    }

    // MARK: The other end
    //
    // A list that holds a window in the middle of its rows keeps the rows after the window in a
    // spill too, and takes them back oldest first: from the bottom of the stack.

    /// Keeps `rows` (newest first, all older than every row held) at the bottom.
    public func pushBottom(_ rows: [Row]) {
        guard !rows.isEmpty else { return }
        queue.async { writeBottom(rows) }
    }

    /// Takes the oldest page off disk (newest first), or nothing when the spill is empty.
    public func popBottom() async -> [Row] {
        await withCheckedContinuation { continuation in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { continuation.resume(returning: readBottom()) }
        }
    }

    /// Moves every row of `other`, all newer than this spill's, on top of it, a page at a time
    /// (never more than a page in memory). Its cost is `other`'s size. Runs after every push and
    /// pop already queued on both; `other` is empty and deleted after.
    public func absorbAbove(_ other: RowSpill) {
        queue.async {
            other.queue.sync {
                while !other.tail.rows.isEmpty || !other.pages().isEmpty {
                    let page = other.readBottom()
                    if !page.isEmpty { write(page) }
                }
                try? FileManager.default.removeItem(at: other.directory)
            }
        }
    }

    /// Moves every row of `other`, all older than this spill's, under it, a page at a time.
    public func absorbBelow(_ other: RowSpill) {
        queue.async {
            other.queue.sync {
                while !other.tail.rows.isEmpty || !other.pages().isEmpty {
                    let page = other.read()
                    if !page.isEmpty { writeBottom(page) }
                }
                try? FileManager.default.removeItem(at: other.directory)
            }
        }
    }


    private static func withAutoreleasePool<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    /// Moves this spill's newest rows, a page at a time, under `other` (whose rows are all newer),
    /// until at least `rows` have moved or this spill is empty; returns how many moved. Never more
    /// than a page in memory. Runs after every push and pop already queued on both (a list whose
    /// reader went far up its history: the turns between there and the window become newer history).
    public func moveTop(atLeast rows: Int, toBottomOf other: RowSpill) async -> Int {
        await withCheckedContinuation { continuation in
            queue.async(qos: .userInitiated, flags: .enforceQoS) {
                var moved = 0
                other.queue.sync {
                    // Each page's rows are let go before the next is read: a seek across a long
                    // chat moved 1,760 turns this way and held all of them until it ended.
                    var more = true
                    while more, moved < rows {
                        Self.withAutoreleasePool {
                            let page = self.read()
                            guard !page.isEmpty else { return more = false }
                            other.writeBottom(page)
                            moved += page.count
                        }
                    }
                }
                continuation.resume(returning: moved)
            }
        }
    }

    /// Moves this spill's oldest rows, a page at a time, on top of `other` (whose rows are all
    /// older), until at least `rows` have moved or this spill is empty; returns how many moved.
    public func moveBottom(atLeast rows: Int, toTopOf other: RowSpill) async -> Int {
        await withCheckedContinuation { continuation in
            queue.async(qos: .userInitiated, flags: .enforceQoS) {
                var moved = 0
                other.queue.sync {
                    // Each page's rows are let go before the next is read: a seek across a long
                    // chat moved 1,760 turns this way and held all of them until it ended.
                    var more = true
                    while more, moved < rows {
                        Self.withAutoreleasePool {
                            let page = self.readBottom()
                            guard !page.isEmpty else { return more = false }
                            other.write(page)
                            moved += page.count
                        }
                    }
                }
                continuation.resume(returning: moved)
            }
        }
    }

    /// Reads up to `count` rows below the newest `skipping`, newest first, and leaves them on disk
    /// (a filtered list looks further back for matches without taking the rows off the stack).
    public func peek(skipping: Int, count: Int) async -> [Row] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: peekRows(skipping: skipping, count: count)) }
        }
    }

    /// Deletes every spilled row. Waits for writes already queued, so none lands after it
    /// (sign-out, a new session of the list).
    public func reset() {
        queue.sync {
            tail.rows = []
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Returns once every push made before it is written (tests and measurements).
    public func flush() {
        queue.sync {}
    }

    /// The rows short of a page that wait in memory, newest first (tests and measurements).
    public func rowsInMemory() -> [Row] {
        queue.sync { tail.rows }
    }

    /// How many rows are on disk (tests and measurements; reads every page).
    public func storedCount() -> Int {
        queue.sync { tail.rows.count + pages().reduce(0) { $0 + (load($1)?.count ?? 0) } }
    }

    // MARK: On the queue

    private func pages() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "page" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func load(_ url: URL) -> [Row]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([Row].self, from: data)
    }

    private func store(_ rows: [Row], at url: URL) {
        // JSON, not a property list: rows carry JSON nulls (tool output) a plist cannot hold.
        guard let data = try? JSONEncoder().encode(rows) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func pageURL(_ sequence: Int) -> URL {
        directory.appending(path: String(format: "%012d.page", sequence))
    }

    private func sequence(of url: URL) -> Int {
        Int(url.deletingPathExtension().lastPathComponent) ?? 0
    }

    /// `rows` are newer than every row held: they go on top. Whole pages go to disk, oldest
    /// first; fewer than a page stay in `tail` until more arrive.
    private func write(_ rows: [Row]) {
        // Newest first: the new rows sit above the tail's.
        let pending = rows + tail.rows
        let whole = pending.count / pageSize * pageSize
        tail.rows = Array(pending.prefix(pending.count - whole))
        guard whole > 0 else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var existing = pages()
        var next = (existing.last.map(sequence) ?? Self.firstSequence) + 1
        // The oldest rows fill the lower pages.
        var end = pending.count
        while end > pending.count - whole {
            let start = end - pageSize
            store(Array(pending[start..<end]), at: pageURL(next))
            existing.append(pageURL(next))
            next += 1
            end = start
        }
        // Past the cap the oldest pages go, as the list dropped rows before there was a spill.
        let maxPages = max(1, maxRows / pageSize)
        if existing.count > maxPages {
            for url in existing.prefix(existing.count - maxPages) { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Where page numbers start: pages put under the stack count down from it.
    private static var firstSequence: Int { 500_000_000_000 }

    /// `rows` (newest first) are older than every row held: they go under the lowest page, in
    /// pages of their own (the last may be short; nothing here assumes a whole page).
    private func writeBottom(_ rows: [Row]) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var next = (pages().first.map(sequence) ?? Self.firstSequence + 1) - 1
        var start = 0
        // The newest of them sit nearest the pages above.
        while start < rows.count, next > 0 {
            let end = min(rows.count, start + pageSize)
            store(Array(rows[start..<end]), at: pageURL(next))
            next -= 1
            start = end
        }
    }

    private func readBottom() -> [Row] {
        if let bottom = pages().first {
            let rows = load(bottom) ?? []
            try? FileManager.default.removeItem(at: bottom)
            return rows
        }
        // No page: the oldest of the rows waiting in memory.
        let count = min(pageSize, tail.rows.count)
        let rows = Array(tail.rows.suffix(count))
        tail.rows.removeLast(count)
        return rows
    }

    private func peekRows(skipping: Int, count: Int) -> [Row] {
        var skip = max(0, skipping), rows: [Row] = []
        func take(_ chunk: [Row]) {
            guard skip < chunk.count else {
                skip -= chunk.count
                return
            }
            rows += chunk[skip...].prefix(count - rows.count)
            skip = 0
        }
        take(tail.rows)
        // Every page on disk is whole: one skipped is not read.
        for url in pages().reversed() where rows.count < count {
            if skip >= pageSize {
                skip -= pageSize
                continue
            }
            take(load(url) ?? [])
        }
        return rows
    }

    private func read() -> [Row] {
        if !tail.rows.isEmpty {
            defer { tail.rows = [] }
            return tail.rows
        }
        guard let top = pages().last else { return [] }
        let rows = load(top) ?? []
        try? FileManager.default.removeItem(at: top)
        return rows
    }
}

/// This run of the app, for spills that must not outlive it (`RowSpill.forThisRun`).
@MainActor
final class RowSpillRun {
    static let id = UUID().uuidString
    /// Lists whose earlier runs' spills were deleted in this run.
    static var purged: Set<String> = []
}
