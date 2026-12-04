import Foundation
import Synchronization

/// The one disk cache every long list shares (cmux-next-ios/docs/infinite-lists.md, rule 7).
///
/// - It lives in `Library/Caches/ListDiskCache` (``standard``), so iOS may purge it, and it never
///   grows without bound: each ``ListDiskQuota`` has a hard cap, and every quota together stays under
///   ``totalCapBytes`` (200 MB).
/// - Entries are blobs under a key. A write past its quota's cap deletes the least recently used
///   entries of that quota first (a read or a write uses an entry). An entry bigger than its quota
///   is refused.
/// - It trims on a memory warning (each quota down to half its cap) and when the device is low on
///   disk (a quarter), checked after every 8 MB written and when the app comes to the foreground
///   (``observeSystemSignals(center:)``; ``trim(_:)`` and ``checkDiskSpace()`` are the seams).
/// - Sign-out empties it (``removeAll()``); an owner that started before can no longer write when
///   it passes the ``epoch`` it started under.
/// - The per-run quota (``ListDiskQuota/windowSpill``), and every key of any quota under
///   ``perRunKeyPrefix``, start empty on each run.
///
/// Threading: every method but ``removeAll()``, ``epoch`` and ``observeSystemSignals(center:)`` reads
/// or writes files on the caller's thread, and must be called off the main thread (a spill's own
/// serial queue, or ``measuredUsage()``). The index is guarded by a `Mutex` held only for index work,
/// never for a file read, write or the first use's directory scan, so ``removeAll()`` and ``epoch``
/// (the main thread's calls) never wait on the disk. The cache is called synchronously from the serial
/// queues of the spills that keep their own order (a push before a pop), which an actor would not keep
/// across separate calls.
public final class ListDiskCache: Sendable {
    /// The most bytes every quota together holds.
    public static let totalCapBytes = 200 << 20
    /// Keys under this prefix live for one run of the app, in any quota: an earlier run's are deleted
    /// when the cache is first used (a spill that holds rows only while the app runs).
    public static let perRunKeyPrefix = "~run/"
    /// Free disk below which the cache trims itself (``TrimReason/lowDisk``).
    public static let defaultLowDiskBytes: Int64 = 1 << 30
    /// Bytes written between two free-disk checks.
    static let diskCheckInterval = 8 << 20

    /// The app's cache in `Library/Caches/ListDiskCache`, trimming itself on memory warnings and low disk.
    public static let standard: ListDiskCache = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let cache = ListDiskCache(directory: base.appending(path: "ListDiskCache", directoryHint: .isDirectory))
        cache.observeSystemSignals(center: .default)
        return cache
    }()

    /// Why the cache trims itself.
    public enum TrimReason: Sendable, Hashable {
        /// The app received a memory warning: each quota goes down to half its cap.
        case memoryWarning
        /// The device is low on disk: each quota goes down to a quarter of its cap.
        case lowDisk

        /// The share of each quota's cap kept.
        public var keptFraction: Double {
            switch self {
            case .memoryWarning: 0.5
            case .lowDisk: 0.25
            }
        }
    }

    /// The cache's folder.
    public let directory: URL
    /// The most bytes every quota together holds.
    public let totalCapBytes: Int
    /// Free disk below which ``checkDiskSpace()`` trims.
    public let lowDiskBytes: Int64
    private let caps: [ListDiskQuota: Int]
    private let availableCapacity: @Sendable (URL) -> Int64?
    private let state = Mutex(State())
    /// Held while the first use scans the disk (never with `state`): one scan, and the index's lock free.
    private let loader = Mutex(())
    /// `State.epoch`, read without the lock.
    private let currentEpoch = Atomic<Int>(0)

    private struct Entry {
        var bytes: Int
        /// Last use: the least recently used entry goes first.
        var tick: UInt64
        /// The write that made it (a read moves `tick`, never this).
        var write: UInt64
        /// Its file is being written: a read of it finds nothing yet, and does not drop it.
        var writing = false
    }

    private struct State {
        var loaded = false
        /// The live store folder under `directory` (a sign-out starts a new one).
        var store = ""
        var entries: [ListDiskQuota: [String: Entry]] = [:]
        var used: [ListDiskQuota: Int] = [:]
        var tick: UInt64 = 0
        var epoch = 0
        var writtenSinceDiskCheck = 0
        /// The folders a sign-out left, being deleted.
        var cleanup: Task<Void, Never>?

        var totalUsed: Int { used.values.reduce(0, +) }

        mutating func nextTick() -> UInt64 {
            tick &+= 1
            return tick
        }
    }

    /// A cache in `directory`. `caps` overrides quotas' caps (tests); `availableCapacity` answers
    /// the free bytes of the volume holding a folder (nil: unknown, never low).
    public init(directory: URL, caps: [ListDiskQuota: Int] = [:], totalCapBytes: Int = ListDiskCache.totalCapBytes,
                lowDiskBytes: Int64 = ListDiskCache.defaultLowDiskBytes,
                availableCapacity: @escaping @Sendable (URL) -> Int64? = { ListDiskCache.volumeAvailableCapacity(at: $0) }) {
        self.directory = directory
        self.caps = caps
        self.totalCapBytes = totalCapBytes
        self.lowDiskBytes = lowDiskBytes
        self.availableCapacity = availableCapacity
    }

    /// The cap of `quota` in this cache.
    public func capBytes(_ quota: ListDiskQuota) -> Int { caps[quota] ?? quota.capBytes }

    /// The folder `quota`'s entries are files in (tests and measurements). Off the main thread.
    public func directory(for quota: ListDiskQuota) -> URL {
        loadIfNeeded()
        return state.withLock { s in
            self.directory.appending(path: s.store, directoryHint: .isDirectory)
                .appending(path: quota.rawValue, directoryHint: .isDirectory)
        }
    }

    /// Bumps on every ``removeAll()``: a writer that passes the epoch it started under writes nothing
    /// after a sign-out. Never waits on the disk (the main thread reads it).
    public var epoch: Int { currentEpoch.load(ordering: .acquiring) }

    // MARK: Entries

    /// Keeps `data` under `key` in `quota`, replacing what the key held, and deletes the quota's least
    /// recently used entries past its cap. False when nothing was kept: the entry is bigger than its
    /// quota, the key is too long for a file name, `epoch` is not the cache's (a sign-out since), or
    /// the write failed. Off the main thread.
    @discardableResult
    public func write(_ data: Data, key: String, quota: ListDiskQuota, epoch: Int? = nil) -> Bool {
        guard let name = Self.fileName(key) else { return false }
        let cap = capBytes(quota)
        let fits = data.count <= cap && data.count <= totalCapBytes
        loadIfNeeded()
        let plan: (url: URL, store: String, write: UInt64, evicted: [URL], checkDisk: Bool)? = state.withLock { s in
            if let epoch, epoch != s.epoch { return nil }
            var evicted: [URL] = []
            if let old = s.entries[quota]?.removeValue(forKey: key) {
                s.used[quota, default: 0] -= old.bytes
                if !fits { evicted.append(url(s, quota, name)) }
            }
            guard fits else { return (url(s, quota, name), s.store, 0, evicted, false) }
            evicted += evict(&s, quota: quota, downTo: cap - data.count, sparing: nil)
            let tick = s.nextTick()
            s.entries[quota, default: [:]][key] = Entry(bytes: data.count, tick: tick, write: tick, writing: true)
            s.used[quota, default: 0] += data.count
            evicted += evictTotal(&s, sparing: (quota, key))
            s.writtenSinceDiskCheck += data.count
            let checkDisk = s.writtenSinceDiskCheck >= Self.diskCheckInterval
            if checkDisk { s.writtenSinceDiskCheck = 0 }
            return (url(s, quota, name), s.store, tick, evicted, checkDisk)
        }
        guard let plan else { return false }
        delete(plan.evicted)
        guard fits else { return false }
        var written = true
        do {
            try FileManager.default.createDirectory(at: plan.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: plan.url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            written = false
        }
        // The file is on disk now: keep it only when its entry is still this write's. A sign-out while
        // it was written (a new store), or an eviction or removal of the key, would otherwise leave an
        // uncounted file, or the signed-out account's rows in a folder the next launch could read.
        let kept: Bool = state.withLock { s in
            guard s.store == plan.store, let entry = s.entries[quota]?[key], entry.write == plan.write else {
                return false
            }
            guard written else {
                s.entries[quota]?[key] = nil
                s.used[quota, default: 0] -= entry.bytes
                return false
            }
            s.entries[quota]?[key]?.writing = false
            return true
        }
        if written, !kept, !replaced(key, quota: quota, since: plan.write, store: plan.store) { delete([plan.url]) }
        if plan.checkDisk { checkDiskSpace() }
        return kept
    }

    /// Whether a later write of `key` holds its entry now (its file is the same path: not deleted).
    private func replaced(_ key: String, quota: ListDiskQuota, since write: UInt64, store: String) -> Bool {
        state.withLock { s in
            guard s.store == store, let entry = s.entries[quota]?[key] else { return false }
            return entry.write > write
        }
    }

    /// The data under `key` in `quota`, and the entry counts as used now; nil when the key holds
    /// nothing (never written, evicted, removed). Off the main thread.
    public func read(_ key: String, quota: ListDiskQuota) -> Data? {
        guard let name = Self.fileName(key) else { return nil }
        loadIfNeeded()
        let found: (url: URL, write: UInt64)? = state.withLock { s in
            guard let entry = s.entries[quota]?[key], !entry.writing else { return nil }
            let tick = s.nextTick()
            s.entries[quota]?[key]?.tick = tick
            return (url(s, quota, name), entry.write)
        }
        guard let found else { return nil }
        guard let data = try? Data(contentsOf: found.url) else {
            // Purged by the system, or deleted by a sign-out while the read ran.
            forget(key, quota: quota, write: found.write)
            return nil
        }
        // Across launches the file's date is its use: a kept quota's eviction order survives a relaunch.
        if !quota.isPerRun {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: found.url.path(percentEncoded: false))
        }
        return data
    }

    /// Whether `key` holds an entry in `quota` (no file is read). Off the main thread.
    public func contains(_ key: String, quota: ListDiskQuota) -> Bool {
        loadIfNeeded()
        return state.withLock { s in
            s.entries[quota]?[key] != nil
        }
    }

    /// Deletes the entry under `key` in `quota`. Off the main thread.
    public func remove(_ key: String, quota: ListDiskQuota) {
        guard let name = Self.fileName(key) else { return }
        loadIfNeeded()
        let gone: URL? = state.withLock { s in
            guard let old = s.entries[quota]?.removeValue(forKey: key) else { return nil }
            s.used[quota, default: 0] -= old.bytes
            return url(s, quota, name)
        }
        if let gone { delete([gone]) }
    }

    /// Deletes every entry of `quota` whose key starts with `prefix` (every entry of it, by default).
    /// Off the main thread.
    public func removeAll(in quota: ListDiskQuota, keyPrefix prefix: String = "") {
        removeAll(in: quota) { $0.hasPrefix(prefix) }
    }

    /// Deletes every entry of `quota` whose key `matches`. Off the main thread.
    public func removeAll(in quota: ListDiskQuota, where matches: (String) -> Bool) {
        loadIfNeeded()
        let gone: [URL] = state.withLock { s in
            guard let entries = s.entries[quota] else { return [] }
            var gone: [URL] = []
            for (key, entry) in entries where matches(key) {
                s.entries[quota]?[key] = nil
                s.used[quota, default: 0] -= entry.bytes
                if let name = Self.fileName(key) { gone.append(url(s, quota, name)) }
            }
            return gone
        }
        delete(gone)
    }

    /// Sign-out: every entry of every quota leaves this device. Returns at once (the main thread may
    /// call it): the cache moves to a new, empty store folder, and the old folders are deleted in the
    /// background (``settle()`` waits for that). The ``epoch`` bumps, so a writer that started before
    /// writes nothing after.
    public func removeAll() {
        let store = Self.newStoreName()
        let directory = directory
        state.withLock { s in
            s.loaded = true
            s.store = store
            s.entries = [:]
            s.used = [:]
            s.epoch += 1
            currentEpoch.store(s.epoch, ordering: .releasing)
            s.writtenSinceDiskCheck = 0
            let previous = s.cleanup
            s.cleanup = Task.detached(priority: .utility) {
                await previous?.value
                let manager = FileManager.default
                // The new store first: it sorts after every older one, so a launch that follows a kill
                // before the old folders are gone still picks it (and deletes them), never the
                // signed-out account's. A write that lands in an old folder after this deletes its own file.
                try? manager.createDirectory(at: directory.appending(path: store, directoryHint: .isDirectory),
                                             withIntermediateDirectories: true)
                let folders = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                for folder in folders where folder.lastPathComponent != store {
                    try? manager.removeItem(at: folder)
                }
            }
        }
    }

    /// Returns once the folders a sign-out left are deleted (tests, diagnostics).
    public func settle() async {
        await state.withLock { $0.cleanup }?.value
    }

    // MARK: Size and trimming

    /// Each quota's bytes and entries against its cap, and the total. Off the main thread; from the
    /// main actor, ``measuredUsage()``.
    public func usage() -> ListDiskUsage {
        loadIfNeeded()
        return state.withLock { s in
            let quotas = ListDiskQuota.allCases.map { quota in
                ListDiskUsage.Quota(quota: quota, bytes: s.used[quota] ?? 0, capBytes: capBytes(quota),
                                    entries: s.entries[quota]?.count ?? 0)
            }
            return ListDiskUsage(quotas: quotas, totalBytes: s.totalUsed, totalCapBytes: totalCapBytes)
        }
    }

    /// ``usage()``, measured off the caller's actor (Settings › Developer).
    @concurrent public func measuredUsage() async -> ListDiskUsage { usage() }

    /// Deletes each quota's least recently used entries down to `reason`'s share of its cap.
    /// Off the main thread.
    public func trim(_ reason: TrimReason) {
        loadIfNeeded()
        let gone: [URL] = state.withLock { s in
            var gone: [URL] = []
            for quota in ListDiskQuota.allCases {
                gone += evict(&s, quota: quota, downTo: Int(Double(capBytes(quota)) * reason.keptFraction), sparing: nil)
            }
            return gone
        }
        delete(gone)
    }

    /// Trims (``TrimReason/lowDisk``) when the volume has less than ``lowDiskBytes`` free; true when it
    /// did. Off the main thread.
    @discardableResult
    public func checkDiskSpace() -> Bool {
        guard let free = availableCapacity(directory), free < lowDiskBytes else { return false }
        trim(.lowDisk)
        return true
    }

    /// Trims on the system's memory warnings, and checks the free disk each time the app comes to
    /// the foreground, both off the main thread. Returns the observers (tests remove them).
    @discardableResult
    public func observeSystemSignals(center: NotificationCenter) -> [any NSObjectProtocol] {
        [
            center.addObserver(forName: Self.memoryWarning, object: nil, queue: nil) { [self] _ in
                Task.detached(priority: .utility) { self.trim(.memoryWarning) }
            },
            center.addObserver(forName: Self.willEnterForeground, object: nil, queue: nil) { [self] _ in
                Task.detached(priority: .utility) { self.checkDiskSpace() }
            },
        ]
    }

    /// The system's memory warning (`UIApplication.didReceiveMemoryWarningNotification`, by its name: the
    /// cache needs no UIKit, and a test posts it to its own center).
    public static let memoryWarning = Notification.Name("UIApplicationDidReceiveMemoryWarningNotification")

    /// The app came to the foreground (`UIApplication.willEnterForegroundNotification`, by its name).
    static let willEnterForeground = Notification.Name("UIApplicationWillEnterForegroundNotification")

    /// The free bytes for important use on the volume holding `url` (nil: unknown).
    public static func volumeAvailableCapacity(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path(percentEncoded: false)), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    // MARK: First use

    /// The first use: picks this device's store folder (deleting any other a sign-out left), drops
    /// what an earlier run kept for its run only (the per-run quotas, ``perRunKeyPrefix`` keys), and
    /// indexes what is on disk, the oldest file first. The scan runs outside the index's lock; a
    /// sign-out during it wins (its new, empty store is kept, the scan dropped).
    private func loadIfNeeded() {
        if state.withLock({ $0.loaded }) { return }
        loader.withLock { _ in
            if state.withLock({ $0.loaded }) { return }
            let scan = scanDisk()
            let over: [URL] = state.withLock { s in
                guard !s.loaded else { return [] }
                s.loaded = true
                s.store = scan.store
                for item in scan.found.sorted(by: { $0.date < $1.date }) {
                    let tick = s.nextTick()
                    s.entries[item.quota, default: [:]][item.key] = Entry(bytes: item.bytes, tick: tick, write: tick)
                    s.used[item.quota, default: 0] += item.bytes
                }
                // A cap lowered since the files were written (or a purge that left the index larger) holds now.
                var over: [URL] = []
                for quota in ListDiskQuota.allCases { over += evict(&s, quota: quota, downTo: capBytes(quota), sparing: nil) }
                over += evictTotal(&s, sparing: nil)
                return over
            }
            delete(over)
        }
    }

    /// What is on disk: the store folder to use, and its entries (file I/O, no lock).
    private func scanDisk() -> (store: String, found: [(quota: ListDiskQuota, key: String, bytes: Int, date: Date)]) {
        let manager = FileManager.default
        let stores = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .map(\.lastPathComponent).filter { $0.hasPrefix("s-") }.sorted()
        let current = stores.last ?? Self.newStoreName()
        for old in stores where old != current {
            try? manager.removeItem(at: directory.appending(path: old, directoryHint: .isDirectory))
        }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        var found: [(quota: ListDiskQuota, key: String, bytes: Int, date: Date)] = []
        for quota in ListDiskQuota.allCases {
            let folder = directory.appending(path: current, directoryHint: .isDirectory)
                .appending(path: quota.rawValue, directoryHint: .isDirectory)
            if quota.isPerRun {
                try? manager.removeItem(at: folder)
                continue
            }
            let files = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
            for file in files {
                let name = file.lastPathComponent
                guard !name.hasPrefix("."), let key = name.removingPercentEncoding,
                      let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
                if key.hasPrefix(Self.perRunKeyPrefix) {
                    try? manager.removeItem(at: file)
                    continue
                }
                found.append((quota, key, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast))
            }
        }
        return (current, found)
    }

    // MARK: Under the lock

    /// Removes `quota`'s least recently used entries from the index until it holds at most `limit`
    /// bytes; returns their files.
    private func evict(_ s: inout State, quota: ListDiskQuota, downTo limit: Int, sparing: String?) -> [URL] {
        guard (s.used[quota] ?? 0) > limit, let entries = s.entries[quota] else { return [] }
        var gone: [URL] = []
        for (key, entry) in entries.sorted(by: { $0.value.tick < $1.value.tick }) {
            guard (s.used[quota] ?? 0) > limit else { break }
            if key == sparing { continue }
            s.entries[quota]?[key] = nil
            s.used[quota, default: 0] -= entry.bytes
            if let name = Self.fileName(key) { gone.append(url(s, quota, name)) }
        }
        return gone
    }

    /// Removes the least recently used entries of any quota until the total fits ``totalCapBytes``.
    private func evictTotal(_ s: inout State, sparing: (ListDiskQuota, String)?) -> [URL] {
        guard s.totalUsed > totalCapBytes else { return [] }
        var all: [(quota: ListDiskQuota, key: String, entry: Entry)] = []
        for (quota, entries) in s.entries {
            for (key, entry) in entries { all.append((quota, key, entry)) }
        }
        var gone: [URL] = []
        var total = s.totalUsed
        for item in all.sorted(by: { $0.entry.tick < $1.entry.tick }) {
            guard total > totalCapBytes else { break }
            if let sparing, sparing.0 == item.quota, sparing.1 == item.key { continue }
            s.entries[item.quota]?[item.key] = nil
            s.used[item.quota, default: 0] -= item.entry.bytes
            total -= item.entry.bytes
            if let name = Self.fileName(item.key) { gone.append(url(s, item.quota, name)) }
        }
        return gone
    }

    private func url(_ s: State, _ quota: ListDiskQuota, _ name: String) -> URL {
        directory.appending(path: s.store, directoryHint: .isDirectory)
            .appending(path: quota.rawValue, directoryHint: .isDirectory)
            .appending(path: name, directoryHint: .notDirectory)
    }

    // MARK: Files

    /// Drops `key`'s entry from the index when it is still the one `write` made (its file is gone).
    private func forget(_ key: String, quota: ListDiskQuota, write: UInt64) {
        state.withLock { s in
            guard let entry = s.entries[quota]?[key], entry.write == write else { return }
            s.entries[quota]?[key] = nil
            s.used[quota, default: 0] -= entry.bytes
        }
    }

    private func delete(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }

    /// A store folder's name: its creation time first, so the newest sorts last.
    private static func newStoreName() -> String {
        let millis = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let hex = String(millis, radix: 16)
        return "s-" + String(repeating: "0", count: max(0, 16 - hex.count)) + hex + "-" + String(UUID().uuidString.prefix(8))
    }

    private static let fileNameCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")

    /// `key` as a file name (percent-escaped, so it reads back as the key); nil when empty or too long.
    static func fileName(_ key: String) -> String? {
        guard !key.isEmpty, let name = key.addingPercentEncoding(withAllowedCharacters: fileNameCharacters),
              name.utf8.count <= 240 else { return nil }
        return name
    }
}
