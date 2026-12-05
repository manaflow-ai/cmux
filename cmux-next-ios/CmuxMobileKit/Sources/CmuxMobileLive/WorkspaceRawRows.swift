import CmuxMobileModel
import Foundation
import os

/// What every Mac's raw workspace rows cost right now, for the performance dashboard and tests.
public struct WorkspaceRowDiskStats: Sendable, Equatable {
    /// Rows held in memory as parsed objects, rows waiting on disk, and the files' size.
    public var memoryRows = 0
    public var diskRows = 0
    public var diskBytes = 0
    /// Rows read back from disk, rows written to it, and rows it could not give back.
    public var reads = 0
    public var writes = 0
    public var lost = 0
    /// Bytes read from and written to the files, and the time each took (a read counts its
    /// parse, as the caller waits for both), in nanoseconds.
    public var readBytes = 0
    public var writtenBytes = 0
    public var readNanos: UInt64 = 0
    public var writeNanos: UInt64 = 0
    /// The slowest single read since `WorkspaceRowDisk.takeSlowestRead`.
    public var slowestReadNanos: UInt64 = 0

    public init() {}
}

public enum WorkspaceRowDisk {
    /// What keeps the rows on disk.
    public enum Kind: String, Sendable, CaseIterable {
        case sqlite, file

        /// The developer switch `workspaces.rowDisk` (SQLite unless it says the file).
        static var chosen: Kind { Kind(rawValue: DevSwitch.workspacesRowDisk.current()) ?? .sqlite }

        func make(directory: URL?) -> (any WorkspaceRowBacking)? {
            switch self {
            case .sqlite: WorkspaceRowTable(directory: directory)
            case .file: WorkspaceRowFile(directory: directory)
            }
        }
    }

    fileprivate static let stats = OSAllocatedUnfairLock(initialState: WorkspaceRowDiskStats())
    public static var current: WorkspaceRowDiskStats { stats.withLock { $0 } }

    /// The slowest read since the last call (the dashboard asks once a second).
    public static func takeSlowestRead() -> UInt64 {
        stats.withLock { stats in
            defer { stats.slowestReadNanos = 0 }
            return stats.slowestReadNanos
        }
    }
}

/// The Mac's raw workspace rows as `WorkspaceProjection` keeps them for its deltas, by row key.
///
/// A delta names one row, and the rows a busy Mac names are its few working workspaces. So only
/// the rows used last stay in memory as parsed objects (`limit` of them, three of the Workspaces
/// list's pages); every other row waits as JSON on disk (`WorkspaceRowBacking`: a SQLite table)
/// and is read back when a delta or a publication names it, on the projection's actor, never
/// the main one. A row used in the last
/// `busySeconds` stays in memory whatever the limit (500 working agents are 500 rows named many
/// times a second: reading and writing them each time would trade memory for CPU and disk wear),
/// up to `busyRoom` times the limit. As parsed objects 5,000
/// workspaces of four tabs cost several times their JSON (`WorkspaceMemoryPerRowTests`). A Mac
/// with no more rows than `limit` never makes the file.
///
/// The file is a cache for this run of the app (Caches, deleted with its projection and at the
/// next launch). A row it cannot give back (the system emptied Caches, a failed read) throws
/// `Lost`: the projection then asks the Mac for its whole list, as after an event gap. A row the
/// file cannot take stays in memory, so a full disk loses nothing.
final class WorkspaceRawRows {
    /// Rows kept parsed in memory.
    static let defaultLimit = 300

    struct Lost: Error {}

    /// A row used this recently is not written out, and the rows in memory never pass this many
    /// times the limit.
    static let defaultBusySeconds: TimeInterval = 10
    static let busyRoom = 8

    private struct Hot {
        var value: [String: Any]
        var used: UInt64
        /// When it was used last (`now`).
        var at: TimeInterval
        /// Not on disk as it is now.
        var dirty: Bool
    }

    private let limit: Int
    private let directory: URL?
    private let busySeconds: TimeInterval
    private let now: () -> TimeInterval
    /// Nothing could leave when last looked at: not looked at again before this time.
    private var holdUntil: TimeInterval = 0
    private var hot: [String: Hot] = [:]
    /// Rows in memory that the file also holds as they are (read back and not changed since).
    private var cleanHot = 0
    private var clock: UInt64 = 0
    private var file: (any WorkspaceRowBacking)?
    private let disk: WorkspaceRowDisk.Kind
    /// The file refused a write: every row then stays in memory.
    private var diskFailed = false
    private var reported = (memory: 0, disk: 0, bytes: 0)

    /// `directory`: where the file goes (tests); nil is this run's folder in Caches. `disk`: what
    /// keeps the rows there (nil: what the developer switch says).
    init(limit: Int = WorkspaceRawRows.defaultLimit, directory: URL? = nil,
         busySeconds: TimeInterval = WorkspaceRawRows.defaultBusySeconds, disk: WorkspaceRowDisk.Kind? = nil,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.limit = max(1, limit)
        self.directory = directory
        self.disk = disk ?? .chosen
        self.busySeconds = busySeconds
        self.now = now
        if directory == nil { WorkspaceRowFolder.purgeEarlierRuns() }
    }

    deinit {
        let reported = reported
        WorkspaceRowDisk.stats.withLock {
            $0.memoryRows -= reported.memory
            $0.diskRows -= reported.disk
            $0.diskBytes -= reported.bytes
        }
    }

    /// Rows in memory and on disk (tests).
    var counts: (memory: Int, disk: Int) { (hot.count, (file?.count ?? 0) - cleanHot) }

    /// Every row anew (a whole list from the Mac), in the Mac's order: the first `limit` stay in
    /// memory, the rest go to disk in one write.
    func reset(_ rows: [(key: String, value: [String: Any])]) {
        hot = [:]
        cleanHot = 0
        holdUntil = 0
        file?.removeAll()
        diskFailed = false
        let time = now()
        var records: [(key: String, data: Data)] = []
        for (index, row) in rows.enumerated() {
            if index >= limit, let data = Self.encode(row.value) {
                records.append((row.key, data))
            } else {
                clock += 1
                // Read, not used: a whole list names every row, and none of them is busy for it.
                hot[row.key] = Hot(value: row.value, used: clock, at: time - busySeconds, dirty: true)
            }
        }
        if !records.isEmpty {
            let written = records.count
            if write(records) {
                note { $0.writes += written }
            } else {
                // Nothing is lost: the rows stay in memory, as before there was a file.
                for row in rows[min(limit, rows.count)...] {
                    clock += 1
                    hot[row.key] = Hot(value: row.value, used: clock, at: time - busySeconds, dirty: true)
                }
            }
        }
        report()
    }

    /// The row `key`. Throws `Lost` when it is neither in memory nor readable from disk.
    func value(_ key: String) throws -> [String: Any] {
        clock += 1
        if hot[key] != nil {
            hot[key]?.used = clock
            hot[key]?.at = now()
            return hot[key]?.value ?? [:]
        }
        let began = DispatchTime.now().uptimeNanoseconds
        guard let data = file?.read(key), let value = Self.decode(data) else {
            note { $0.lost += 1 }
            throw Lost()
        }
        let took = DispatchTime.now().uptimeNanoseconds - began, bytes = data.count
        note {
            $0.reads += 1
            $0.readBytes += bytes
            $0.readNanos += took
            $0.slowestReadNanos = max($0.slowestReadNanos, took)
        }
        hot[key] = Hot(value: value, used: clock, at: now(), dirty: false)
        cleanHot += 1
        evict()
        report()
        return value
    }

    func set(_ value: [String: Any], for key: String) {
        clock += 1
        if let old = hot[key], !old.dirty { cleanHot -= 1 }
        // The file's copy is the row as it was: only the one in memory counts now.
        file?.remove(key)
        hot[key] = Hot(value: value, used: clock, at: now(), dirty: true)
        evict()
        report()
    }

    func remove(_ key: String) {
        if let old = hot.removeValue(forKey: key), !old.dirty { cleanHot -= 1 }
        file?.remove(key)
        report()
    }

    /// Past `limit`, the quarter used longest ago goes to disk (rows unchanged since they were
    /// read are there already), so a run of rows read once costs one sort a quarter, not one a row.
    /// Busy rows stay, until memory holds `busyRoom` times the limit: then the oldest of them go.
    private func evict() {
        guard hot.count > limit, !diskFailed else { return }
        let time = now()
        let over = hot.count - limit * Self.busyRoom
        guard time >= holdUntil || over > 0 else { return }
        let must = over > 0 ? over + limit / 4 : 0
        let want = max(1, hot.count - limit + limit / 4)
        var leaving: [(key: String, value: Hot)] = []
        for (index, row) in hot.sorted(by: { $0.value.used < $1.value.used }).enumerated() {
            // Oldest first: at the first busy row, every row after it is busy too.
            guard leaving.count < want, index < must || time - row.value.at >= busySeconds else { break }
            leaving.append(row)
        }
        guard !leaving.isEmpty else {
            holdUntil = time + 1
            return
        }
        var records: [(key: String, data: Data)] = []
        for (key, row) in leaving where row.dirty {
            guard let data = Self.encode(row.value) else {
                diskFailed = true
                return
            }
            records.append((key, data))
        }
        if !records.isEmpty {
            let written = records.count
            guard write(records) else { return }
            note { $0.writes += written }
        }
        for (key, row) in leaving {
            hot.removeValue(forKey: key)
            if !row.dirty { cleanHot -= 1 }
        }
    }

    private func write(_ records: [(key: String, data: Data)]) -> Bool {
        if file == nil, !diskFailed { file = disk.make(directory: directory) }
        let began = DispatchTime.now().uptimeNanoseconds
        guard let file, file.write(records) else {
            diskFailed = true
            return false
        }
        let took = DispatchTime.now().uptimeNanoseconds - began, bytes = records.reduce(0) { $0 + $1.data.count }
        note {
            $0.writtenBytes += bytes
            $0.writeNanos += took
        }
        return true
    }

    private func note(_ change: @Sendable (inout WorkspaceRowDiskStats) -> Void) {
        WorkspaceRowDisk.stats.withLock { change(&$0) }
    }

    private func report() {
        let now = (memory: hot.count, disk: (file?.count ?? 0) - cleanHot, bytes: file?.bytes ?? 0)
        guard now != reported else { return }
        let was = reported
        reported = now
        WorkspaceRowDisk.stats.withLock {
            $0.memoryRows += now.memory - was.memory
            $0.diskRows += now.disk - was.disk
            $0.diskBytes += now.bytes - was.bytes
        }
    }

    private static func encode(_ value: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(value) else { return nil }
        return try? JSONSerialization.data(withJSONObject: value)
    }

    private static func decode(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// Records on disk by key, for one owner on one thread at a time. A record written again takes
/// the old one's place.
protocol WorkspaceRowBacking: AnyObject {
    /// Records held, and the bytes they take on disk.
    var count: Int { get }
    var bytes: Int { get }
    /// Keeps `records` in one write. False when it did not take them (nothing changed).
    func write(_ records: [(key: String, data: Data)]) -> Bool
    func read(_ key: String) -> Data?
    func remove(_ key: String)
    func removeAll()
}

/// This run's folder for the rows on disk, in Caches; the folders earlier runs left are deleted.
enum WorkspaceRowFolder {
    private static let run = UUID().uuidString
    private static let purged = OSAllocatedUnfairLock(initialState: false)

    private static var root: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appending(path: "WorkspaceRows", directoryHint: .isDirectory)
    }

    static var current: URL { root.appending(path: run, directoryHint: .isDirectory) }

    /// Deletes the files earlier runs of the app left (one that was killed never deleted its own),
    /// once a run, off the caller's thread: as the first Mac's line is made, whether or not this
    /// run ever writes a file.
    static func purgeEarlierRuns() {
        let first = purged.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard first else { return }
        let root = root, current = run
        DispatchQueue.global(qos: .utility).async {
            let runs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for run in runs where run.lastPathComponent != current { try? FileManager.default.removeItem(at: run) }
        }
    }
}

/// The rows in one SQLite table by key (`SQLiteFile`), in a database of its own for this run.
/// A removed record goes with the next write, so a row that changes many times a second while
/// it is in memory costs the disk nothing.
final class WorkspaceRowTable: WorkspaceRowBacking {
    private let url: URL
    private let database: SQLiteFile
    /// The keys whose record in the table is the row as it is.
    private var keys: Set<String> = []
    /// Keys whose record is no longer the row: deleted with the next write.
    private var stale: Set<String> = []
    private(set) var bytes = 0

    var count: Int { keys.count }

    /// Nil when the database cannot be made.
    init?(directory: URL?) {
        let folder = directory ?? WorkspaceRowFolder.current
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(UUID().uuidString).sqlite")
        self.url = url
        guard let database = SQLiteFile(url: url, journal: .scratch),
              database.run("CREATE TABLE IF NOT EXISTS row(key TEXT PRIMARY KEY, data BLOB NOT NULL)") else {
            SQLiteFile.remove(at: url)
            return nil
        }
        self.database = database
    }

    deinit {
        database.close()
        SQLiteFile.remove(at: url)
    }

    func write(_ records: [(key: String, data: Data)]) -> Bool {
        let done = database.transaction {
            for key in stale {
                guard database.run("DELETE FROM row WHERE key = ?", [.text(key)]) else { return false }
            }
            for record in records {
                guard database.run("INSERT OR REPLACE INTO row(key, data) VALUES(?, ?)", [.text(record.key), .blob(record.data)]) else { return false }
            }
            return true
        }
        guard done else { return false }
        stale = []
        for record in records { keys.insert(record.key) }
        measure()
        return true
    }

    func read(_ key: String) -> Data? {
        guard keys.contains(key) else { return nil }
        return database.first("SELECT data FROM row WHERE key = ?", [.text(key)]) { $0.blob(0) }
    }

    func remove(_ key: String) {
        guard keys.remove(key) != nil else { return }
        stale.insert(key)
        if keys.isEmpty { removeAll() }
    }

    func removeAll() {
        keys = []
        stale = []
        database.run("DELETE FROM row")
        measure()
    }

    /// The pages in use (a deleted record's pages are free for the next one, and count nothing).
    private func measure() {
        bytes = database.usedBytes
    }
}

/// One append-only file of records by key; where each record is stays in memory (a key, an
/// offset and a length a row). A record written again leaves its old bytes behind, and the file is
/// written afresh once those are most of it. What kept the rows before the SQLite table: the
/// developer switch `workspaces.rowDisk` brings it back, to compare the two.
final class WorkspaceRowFile: WorkspaceRowBacking {
    private struct Place {
        var offset: UInt64
        var length: Int
    }

    private let url: URL
    private var handle: FileHandle
    private var places: [String: Place] = [:]
    private var end: UInt64 = 0
    /// Bytes of the records `places` names.
    private var live = 0

    /// Left-behind bytes the file may hold before it is written afresh.
    static let slack = 1 << 20

    var count: Int { places.count }
    var bytes: Int { Int(end) }

    /// Nil when the file cannot be made.
    init?(directory: URL?) {
        let folder = directory ?? WorkspaceRowFolder.current
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            url = folder.appending(path: "\(UUID().uuidString).rows")
            guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { return nil }
            handle = try FileHandle(forUpdating: url)
        } catch {
            return nil
        }
    }

    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }

    /// Appends `records` in one write. False when the file did not take them (nothing changed).
    func write(_ records: [(key: String, data: Data)]) -> Bool {
        var buffer = Data()
        buffer.reserveCapacity(records.reduce(0) { $0 + $1.data.count })
        for record in records { buffer.append(record.data) }
        do {
            try handle.seek(toOffset: end)
            try handle.write(contentsOf: buffer)
        } catch {
            return false
        }
        var offset = end
        for record in records {
            if let old = places[record.key] { live -= old.length }
            places[record.key] = Place(offset: offset, length: record.data.count)
            live += record.data.count
            offset += UInt64(record.data.count)
        }
        end = offset
        compactIfNeeded()
        return true
    }

    func read(_ key: String) -> Data? {
        guard let place = places[key] else { return nil }
        do {
            try handle.seek(toOffset: place.offset)
            guard let data = try handle.read(upToCount: place.length), data.count == place.length else { return nil }
            return data
        } catch {
            return nil
        }
    }

    func remove(_ key: String) {
        if let old = places.removeValue(forKey: key) { live -= old.length }
        if places.isEmpty { removeAll() }
    }

    func removeAll() {
        places = [:]
        live = 0
        end = 0
        try? handle.truncate(atOffset: 0)
    }

    /// The live records alone, in a new file that takes this one's place. A step that fails
    /// leaves the file as it was: left-behind bytes cost disk, never a row.
    private func compactIfNeeded() {
        guard Int(end) - live > max(Self.slack, live) else { return }
        let next = url.appendingPathExtension("next")
        guard FileManager.default.createFile(atPath: next.path, contents: nil,
                                             attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]),
              let writer = try? FileHandle(forUpdating: next) else {
            try? FileManager.default.removeItem(at: next)
            return
        }
        var moved: [String: Place] = [:]
        var offset: UInt64 = 0
        do {
            for (key, place) in places.sorted(by: { $0.value.offset < $1.value.offset }) {
                try handle.seek(toOffset: place.offset)
                guard let data = try handle.read(upToCount: place.length), data.count == place.length else { throw CocoaError(.fileReadCorruptFile) }
                try writer.write(contentsOf: data)
                moved[key] = Place(offset: offset, length: place.length)
                offset += UInt64(place.length)
            }
            // One step: the new file takes the old one's name, and `writer` stays open on it.
            guard rename(next.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? writer.close()
            try? FileManager.default.removeItem(at: next)
            return
        }
        try? handle.close()
        handle = writer
        places = moved
        end = offset
    }
}
