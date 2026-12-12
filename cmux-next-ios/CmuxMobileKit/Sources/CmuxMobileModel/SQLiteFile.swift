import Foundation
import SQLite3

/// One SQLite database file, through the system's own library: the Workspaces list's rows on
/// disk (`LiveSnapshotStore`, `WorkspaceRawRows`). Small on purpose: statements are compiled once
/// and kept by their text, values go in and come out by position.
///
/// A connection is used by one thread at a time; its owner sees to that (a queue or an actor).
/// Two connections on one file may run at the same time (`journal: .wal`: a reader never waits
/// for the writer).
public final class SQLiteFile {
    public enum Journal: Sendable {
        /// Kept across launches: a write that the app or the phone did not finish is undone.
        case wal
        /// A file for this run of the app only: nothing is synced, and nothing but this
        /// connection opens it.
        case scratch
        /// A file for this run of the app only, read through a second connection while this one
        /// writes: nothing is synced, and a reader never waits for the writer.
        case scratchShared
    }

    public enum Value: Sendable {
        case text(String)
        case blob(Data)
        case int(Int)
        case real(Double)
        case null
    }

    /// One row of a result, by column position.
    public struct Row {
        fileprivate let statement: OpaquePointer

        public func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }

        public func blob(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }

        public func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
        public func real(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        public func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    }

    public let url: URL
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    /// The result code of the last statement that failed (its low byte: the kind of failure).
    private var failure = SQLITE_OK

    /// `SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION`: readable once the
    /// phone was unlocked after a restart, like the files this store replaces.
    private static let protection: Int32 = 0x0030_0000
    /// The page cache a connection may hold, in KiB: the rows wait on disk to keep memory small.
    private static let cacheKiB = 256

    /// Nil when the file cannot be opened. `create`: make it when it is not there.
    public init?(url: URL, journal: Journal = .wal, create: Bool = true) {
        self.url = url
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | Self.protection
        if create { flags |= SQLITE_OPEN_CREATE }
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            handle = nil
            return nil
        }
        sqlite3_busy_timeout(handle, 2_000)
        switch journal {
        case .wal:
            run("PRAGMA journal_mode = WAL")
            run("PRAGMA synchronous = NORMAL")
            // A large save's log is cut back to this once its pages are in the file.
            run("PRAGMA journal_size_limit = 1048576")
        case .scratchShared:
            run("PRAGMA journal_mode = WAL")
            run("PRAGMA synchronous = OFF")
            run("PRAGMA journal_size_limit = 1048576")
        case .scratch:
            run("PRAGMA locking_mode = EXCLUSIVE")
            run("PRAGMA journal_mode = MEMORY")
            run("PRAGMA synchronous = OFF")
        }
        run("PRAGMA cache_size = -\(Self.cacheKiB)")
        run("PRAGMA temp_store = MEMORY")
    }

    deinit { close() }

    /// Closes the file. Every later call fails.
    public func close() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements = [:]
        sqlite3_close(handle)
        handle = nil
    }

    /// Runs `sql` to its end. False when it failed.
    @discardableResult
    public func run(_ sql: String, _ values: [Value] = []) -> Bool {
        each(sql, values) { _ in }
    }

    /// Runs `sql` and hands each row of its result to `read`. False when it failed (rows
    /// already handed over were read).
    @discardableResult
    public func each(_ sql: String, _ values: [Value] = [], _ read: (Row) -> Void) -> Bool {
        guard let statement = statement(sql) else { return false }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            guard Self.bind(value, to: statement, at: Int32(offset + 1)) == SQLITE_OK else { return false }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: read(Row(statement: statement))
            case SQLITE_DONE: return true
            case let code:
                failure = code & 0xff
                return false
            }
        }
    }

    /// The first row of `sql`, read by `read`; nil when there is none or it failed.
    public func first<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) -> T) -> T? {
        var result: T?
        each(sql, values) { row in if result == nil { result = read(row) } }
        return result
    }

    /// `body` as one write: all of it or none. False when it or its commit failed.
    @discardableResult
    public func transaction(_ body: () -> Bool) -> Bool {
        guard run("BEGIN IMMEDIATE") else { return false }
        guard body(), run("COMMIT") else {
            run("ROLLBACK")
            return false
        }
        return true
    }

    /// The format number the file carries (`PRAGMA user_version`; 0 in a new file).
    public var version: Int {
        get { first("PRAGMA user_version") { $0.int(0) } ?? -1 }
        set { run("PRAGMA user_version = \(newValue)") }
    }

    /// A statement failed because the file is not a database, or is a damaged one (and not
    /// because it could not be read just now: locked, busy, or the phone not unlocked yet).
    public var isDamaged: Bool { failure == SQLITE_NOTADB || failure == SQLITE_CORRUPT }

    /// The file's size in bytes, as the database counts its pages.
    public var bytes: Int {
        (first("PRAGMA page_count") { $0.int(0) } ?? 0) * (first("PRAGMA page_size") { $0.int(0) } ?? 0)
    }

    /// The bytes of the pages that hold something (a deleted row's pages wait for the next one).
    public var usedBytes: Int {
        let pages = (first("PRAGMA page_count") { $0.int(0) } ?? 0) - (first("PRAGMA freelist_count") { $0.int(0) } ?? 0)
        return max(0, pages) * (first("PRAGMA page_size") { $0.int(0) } ?? 0)
    }

    private func statement(_ sql: String) -> OpaquePointer? {
        if let kept = statements[sql] { return kept }
        guard handle != nil else { return nil }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            failure = code & 0xff
            sqlite3_finalize(statement)
            return nil
        }
        statements[sql] = statement
        return statement
    }

    /// The library copies what it is given before the call returns.
    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private static func bind(_ value: Value, to statement: OpaquePointer, at index: Int32) -> Int32 {
        switch value {
        case .text(let text): sqlite3_bind_text(statement, index, text, -1, transient)
        case .blob(let data):
            data.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0) : data.withUnsafeBytes {
                sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient)
            }
        case .int(let int): sqlite3_bind_int64(statement, index, Int64(int))
        case .real(let real): sqlite3_bind_double(statement, index, real)
        case .null: sqlite3_bind_null(statement, index)
        }
    }

    /// Deletes a database file and what the library keeps beside it.
    public static func remove(at url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }
}
