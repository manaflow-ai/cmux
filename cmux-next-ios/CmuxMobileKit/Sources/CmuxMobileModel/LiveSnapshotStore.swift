import Foundation

/// What the phone last saw from the live service for one account: the space
/// it used, that space's Macs, the Mac it linked to, and each Mac's
/// workspaces. Restored at launch so the screens show last-known data
/// (marked cached) and the link can dial before the service is asked anything.
public struct LiveSnapshot: Equatable, Sendable {
    public var teamID: String
    public var teamName: String
    public var macs: [MacDevice]
    /// The Mac the link last reached.
    public var linkedMacID: String?
    /// Mac id → its workspaces when it last answered, and when that was.
    public var workspaces: [String: MacWorkspaces]

    public struct MacWorkspaces: Equatable, Sendable {
        /// The Mac's cached workspaces: all of them, or (read at launch) only the first screen's,
        /// in the order the Workspaces list shows them.
        public var workspaces: [Workspace]
        public var savedAt: Date
        /// How many workspaces the cache holds for the Mac. More than `workspaces.count` while
        /// only the first screen's rows are read: the rest wait in the database.
        public var total: Int
        /// Names the save these rows are of; the rest of another save's rows is not theirs.
        public var tailToken: String?

        public init(workspaces: [Workspace], savedAt: Date, total: Int? = nil, tailToken: String? = nil) {
            self.workspaces = workspaces
            self.savedAt = savedAt
            self.total = max(total ?? workspaces.count, workspaces.count)
            self.tailToken = tailToken
        }

        /// Every cached row is here (not only the first screen's).
        public var isComplete: Bool { workspaces.count >= total }
    }

    public init(teamID: String, teamName: String, macs: [MacDevice], linkedMacID: String?, workspaces: [String: MacWorkspaces]) {
        self.teamID = teamID
        self.teamName = teamName
        self.macs = macs
        self.linkedMacID = linkedMacID
        self.workspaces = workspaces
    }

    /// One Mac's cached rows in the order the Workspaces list shows them for a cached Mac
    /// (`WorkspaceInbox`: nothing is shown as needing you, the pinned rows first in their pin
    /// order, then the rest newest first, which is the Mac's sidebar order when the Mac told it).
    /// The cache keeps its first rows in this order, so the first screen reads only them.
    public static func listOrder(_ rows: [Workspace]) -> [Workspace] {
        let pinned = rows.indices.filter { rows[$0].isPinned }
            .sorted { (rows[$0].pinIndex ?? .max, $0) < (rows[$1].pinIndex ?? .max, $1) }
        return pinned.map { rows[$0] } + newestFirst(rows.indices.filter { !rows[$0].isPinned }, rows).map { rows[$0] }
    }

    /// `WorkspaceInbox.newestFirst` over `indices` of `rows` (an offline Mac's fold shows its rows in this order).
    static func newestFirst(_ indices: [Int], _ rows: [Workspace]) -> [Int] {
        indices.sorted { i, j in
            let a = rows[i], b = rows[j]
            switch (a.sidebarIndex, b.sidebarIndex) {
            case let (x?, y?): return (a.macID, x) == (b.macID, y) ? i < j : (a.macID, x) < (b.macID, y)
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): break
            }
            if a.hasActivityTime != b.hasActivityTime { return a.hasActivityTime }
            if a.hasActivityTime, a.lastActivityAt != b.lastActivityAt { return a.lastActivityAt > b.lastActivityAt }
            if a.focusOrder != b.focusOrder { return a.focusOrder > b.focusOrder }
            return i < j
        }
    }
}

/// The Workspaces cache on disk: one SQLite database per account in Application Support, written
/// off the main thread (verify/persistence.md). Sign-out removes it all.
///
/// A row of the database is one workspace: its Mac, its place in the list's order, whether the
/// first screen shows it, and the workspace itself as JSON. A launch reads only the first
/// screen's rows (an index names them), so a Mac with 5,000 workspaces paints as fast as one
/// with 20; the rest is read after the first frame (`loadRest`). A save writes the rows that
/// changed since the last one and moves the ones that only changed place, in one transaction: a
/// launch never reads half a save.
///
/// The format is versioned (`PRAGMA user_version`): a database of another version, or one that
/// cannot be read, is deleted and the launch starts as with none. Each Mac keeps at most
/// `maxRowsPerMac` rows, the last in list order go first.
public final class LiveSnapshotStore: @unchecked Sendable {
    /// The on-disk format. Bump it when the tables or `Head` change shape: older caches drop themselves.
    public static let formatVersion = 4
    /// Rows per Mac the first screen reads: a tall iPad's first screen, with room for pins.
    public static let firstScreenRows = 40
    /// Rows per Mac the cache keeps at most.
    public static let maxRowsPerMac = 5_000

    /// What the last `loadFirstScreen` read: the work the first frame waits on.
    public struct FirstScreenRead: Equatable, Sendable {
        public var bytes: Int
        public var rows: Int
    }

    /// The space and its Macs, as one JSON value under `head` in the `meta` table.
    private struct Head: Codable, Equatable {
        var teamID: String
        var teamName: String
        var macs: [MacDevice]
        var linkedMacID: String?
    }

    /// What saving has cost since this store was made, for the performance dashboard: saves, the
    /// bytes they wrote, the time they took (off the main thread), and the cache's size on disk
    /// after the last one.
    public struct DiskStats: Equatable, Sendable {
        public var saves = 0
        public var writtenBytes = 0
        public var nanos: UInt64 = 0
        public var bytesOnDisk = 0
        /// Rows the saves wrote, and rows they only moved to another place in the list.
        public var rowsWritten = 0
        public var rowsMoved = 0

        public init() {}
    }

    /// A row as the database holds it, by what this run's saves wrote: its content's hash (this
    /// run's, never stored), its place, its place in the Mac's own order and whether the first
    /// screen reads it.
    private struct Stored {
        var hash: Int?
        var place: Int
        var side: Int?
        var first: Bool
    }

    /// An account's open database and what this run knows it holds (on `queue` only).
    private final class Account {
        let file: SQLiteFile
        /// Mac id → row id → the row as stored. A Mac not here was not saved in this run.
        var rows: [String: [String: Stored]] = [:]
        var head: Head?
        /// Saves that failed one after the other.
        var failures = 0

        init(file: SQLiteFile) { self.file = file }
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "dev.cmux.mobile.snapshot", qos: .utility)
    private let lock = NSLock()
    private var firstScreenRead: FirstScreenRead?
    private var diskStats = DiskStats()
    /// On `queue` only.
    private var accounts: [String: Account] = [:]

    public var disk: DiskStats { lock.withLock { diskStats } }

    public init(directory: URL) {
        self.directory = directory
    }

    public static let standard: LiveSnapshotStore = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return LiveSnapshotStore(directory: base.appending(path: "cmux-mobile-live", directoryHint: .isDirectory))
    }()

    public var lastFirstScreenRead: FirstScreenRead? { lock.withLock { firstScreenRead } }

    private static func safe(_ id: String) -> String {
        id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? String($0) : "_" }.joined()
    }

    private func accountDirectory(_ accountID: String) -> URL {
        directory.appending(path: "account-\(Self.safe(accountID))", directoryHint: .isDirectory)
    }

    /// The account's database (public for tests of an unreadable one).
    public func databaseFile(_ accountID: String) -> URL { accountDirectory(accountID).appending(path: "list.sqlite") }

    /// Formats 1 and 2 (JSON files: the whole snapshot in one, then a head and a tail a Mac).
    /// Not read; deleted when found.
    private func removeEarlierFormats(_ accountID: String) {
        let fileManager = FileManager.default
        let legacy = directory.appending(path: "snapshot-\(Self.safe(accountID)).json")
        if fileManager.fileExists(atPath: legacy.path) { try? fileManager.removeItem(at: legacy) }
        let folder = accountDirectory(accountID)
        guard fileManager.fileExists(atPath: folder.appending(path: "head.json").path) else { return }
        for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".json") {
            try? fileManager.removeItem(at: folder.appending(path: name))
        }
    }

    private static let schema = [
        "CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value BLOB NOT NULL)",
        "CREATE TABLE IF NOT EXISTS mac(id TEXT PRIMARY KEY, saved_at REAL NOT NULL, total INTEGER NOT NULL, token TEXT NOT NULL)",
        """
        CREATE TABLE IF NOT EXISTS row(mac TEXT NOT NULL, id TEXT NOT NULL, place INTEGER NOT NULL,
        first INTEGER NOT NULL, side INTEGER, body BLOB NOT NULL, PRIMARY KEY(mac, id))
        """,
        "CREATE INDEX IF NOT EXISTS row_place ON row(mac, place)",
        "CREATE INDEX IF NOT EXISTS row_first ON row(mac, place) WHERE first = 1",
    ]

    /// Forgets the account's cache: its open database (after the writes queued before this), then its files.
    private func drop(_ accountID: String) {
        let folder = accountDirectory(accountID)
        queue.sync {
            accounts.removeValue(forKey: accountID)?.file.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// The cache as the first screen needs it: the space, its Macs and each Mac's first rows in
    /// list order (`MacWorkspaces.total` says how many the Mac has). One connection of its own,
    /// so it never waits for a save. Nil when there is no cache or it cannot be read; one of
    /// another version, or that is not a database, is deleted (one that could not be read just
    /// now, the phone not unlocked since its restart, is left for the next launch).
    public func loadFirstScreen(accountID: String) -> LiveSnapshot? {
        removeEarlierFormats(accountID)
        let url = databaseFile(accountID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let file = SQLiteFile(url: url, create: false) else { return nil }
        // One look at the database for all the reads: a save between two of them changes none.
        file.run("BEGIN")
        var bytes = 0
        let version = file.version
        let head = version == Self.formatVersion
            ? file.first("SELECT value FROM meta WHERE key = 'head'") { $0.blob(0) }.flatMap { data -> Head? in
                bytes += data.count
                return try? JSONDecoder().decode(Head.self, from: data)
            } : nil
        guard let head else {
            let unusable = file.isDamaged || (version >= 0 && version != Self.formatVersion)
            file.close()
            if unusable { drop(accountID) }
            return nil
        }
        var lists: [String: LiveSnapshot.MacWorkspaces] = [:]
        file.each("SELECT id, saved_at, total, token FROM mac") { row in
            lists[row.text(0)] = LiveSnapshot.MacWorkspaces(workspaces: [], savedAt: Date(timeIntervalSinceReferenceDate: row.real(1)),
                                                             total: row.int(2), tailToken: row.text(3))
        }
        let decoder = JSONDecoder()
        var rows = 0
        for macID in Array(lists.keys) {
            var first: [Workspace] = []
            file.each("SELECT body, side FROM row WHERE mac = ? AND first = 1 ORDER BY place", [.text(macID)]) { row in
                let data = row.blob(0)
                bytes += data.count
                if let workspace = Self.workspace(data, side: row, decoder) { first.append(workspace) }
            }
            rows += first.count
            lists[macID]?.workspaces = first
        }
        file.run("COMMIT")
        lock.withLock { firstScreenRead = FirstScreenRead(bytes: bytes, rows: rows) }
        // Closed off this thread (the last connection to close moves the log into the file), and
        // the cache's size, for the dashboard, measured after the first frame's work.
        let folder = accountDirectory(accountID)
        nonisolated(unsafe) let closing = file
        queue.async { [self] in
            closing.close()
            let onDisk = Self.size(of: folder)
            lock.withLock { if diskStats.saves == 0 { diskStats.bytesOnDisk = onDisk } }
        }
        return LiveSnapshot(teamID: head.teamID, teamName: head.teamName, macs: head.macs,
                            linkedMacID: head.linkedMacID, workspaces: lists)
    }

    /// The rest of each Mac whose rows `snapshot` holds only the first screen of, read off the
    /// main thread: the Mac's whole cached list, first rows first. A Mac saved again since
    /// `snapshot` was read (another token) keeps its first rows, as a whole list of those: the
    /// rows now stored are that save's.
    public func loadRest(_ snapshot: LiveSnapshot, accountID: String) async -> [String: LiveSnapshot.MacWorkspaces] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readRest(snapshot, accountID: accountID)) }
        }
    }

    private func readRest(_ snapshot: LiveSnapshot, accountID: String) -> [String: LiveSnapshot.MacWorkspaces] {
        var result: [String: LiveSnapshot.MacWorkspaces] = [:]
        let file = account(accountID, create: false)?.file
        let decoder = JSONDecoder()
        for (macID, list) in snapshot.workspaces where !list.isComplete {
            var rows = list.workspaces
            if let file, file.first("SELECT token FROM mac WHERE id = ?", [.text(macID)], { $0.text(0) }) == list.tailToken {
                file.each("SELECT body, side FROM row WHERE mac = ? AND first = 0 ORDER BY place", [.text(macID)]) { row in
                    if let workspace = Self.workspace(row.blob(0), side: row, decoder) { rows.append(workspace) }
                }
            }
            result[macID] = LiveSnapshot.MacWorkspaces(workspaces: rows, savedAt: list.savedAt, tailToken: list.tailToken)
        }
        return result
    }

    /// A stored row: its body, and its place in the Mac's own order from the column beside it
    /// (column 1 of `row`), which a reorder rewrites without the body.
    private static func workspace(_ body: Data, side row: SQLiteFile.Row, _ decoder: JSONDecoder) -> Workspace? {
        guard var workspace = try? decoder.decode(Workspace.self, from: body) else { return nil }
        workspace.sidebarIndex = row.isNull(1) ? nil : row.int(1)
        return workspace
    }

    /// The whole cache, every row (tests; the app reads `loadFirstScreen` and then `loadRest`).
    public func load(accountID: String) -> LiveSnapshot? {
        guard var snapshot = loadFirstScreen(accountID: accountID) else { return nil }
        let rest = queue.sync { readRest(snapshot, accountID: accountID) }
        for (macID, list) in rest { snapshot.workspaces[macID] = list }
        return snapshot
    }

    /// Saves `snapshot` off the main thread. A Mac whose rows are all here has its changed rows
    /// written; one that holds only its first screen (read at launch, its Mac not answered
    /// since) keeps the rows it has.
    public func save(_ snapshot: LiveSnapshot, accountID: String) {
        queue.async { self.write(snapshot, accountID: accountID) }
    }

    /// The account's open database, made (with its tables) when it is not there and `create`.
    /// One of another version, or that is not a database, is deleted first; one that cannot be
    /// read just now is left alone. On `queue`.
    private func account(_ accountID: String, create: Bool) -> Account? {
        if let open = accounts[accountID] { return open }
        let url = databaseFile(accountID)
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: url.path) {
            guard create else { return nil }
            try? fileManager.createDirectory(at: accountDirectory(accountID), withIntermediateDirectories: true)
        }
        for attempt in 0..<2 {
            guard let file = SQLiteFile(url: url, create: create) else { return nil }
            let version = file.version
            if version == Self.formatVersion || (version == 0 && create) {
                if Self.schema.allSatisfy({ file.run($0) }) {
                    if version == 0 { file.version = Self.formatVersion }
                    let account = Account(file: file)
                    accounts[accountID] = account
                    return account
                }
            }
            let unusable = file.isDamaged || (version >= 0 && version != Self.formatVersion)
            file.close()
            // Another version, or not a database: nothing will read it.
            guard unusable else { return nil }
            SQLiteFile.remove(at: url)
            guard create, attempt == 0 else { return nil }
        }
        return nil
    }

    private func write(_ snapshot: LiveSnapshot, accountID: String) {
        removeEarlierFormats(accountID)
        let began = DispatchTime.now().uptimeNanoseconds
        var written = 0, rowsWritten = 0, rowsMoved = 0
        let folder = accountDirectory(accountID)
        defer {
            let onDisk = Self.size(of: folder)
            let took = DispatchTime.now().uptimeNanoseconds - began
            lock.withLock {
                diskStats.saves += 1
                diskStats.writtenBytes += written
                diskStats.nanos += took
                diskStats.bytesOnDisk = onDisk
                diskStats.rowsWritten += rowsWritten
                diskStats.rowsMoved += rowsMoved
            }
        }
        guard let account = account(accountID, create: true) else { return }
        let file = account.file
        let encoder = JSONEncoder()
        var known = account.rows
        let head = Head(teamID: snapshot.teamID, teamName: snapshot.teamName, macs: snapshot.macs, linkedMacID: snapshot.linkedMacID)
        let saved = file.transaction {
            if head != account.head {
                guard let data = try? encoder.encode(head),
                      file.run("INSERT OR REPLACE INTO meta(key, value) VALUES('head', ?)", [.blob(data)]) else { return false }
                written += data.count
            }
            var listed: Set<String> = []
            file.each("SELECT id FROM mac") { listed.insert($0.text(0)) }
            for macID in listed where snapshot.workspaces[macID] == nil {
                guard file.run("DELETE FROM mac WHERE id = ?", [.text(macID)]),
                      file.run("DELETE FROM row WHERE mac = ?", [.text(macID)]) else { return false }
                known[macID] = nil
            }
            for (macID, list) in snapshot.workspaces {
                guard list.isComplete else {
                    // Only its first screen is here: its rows stay as its last save left them (a
                    // Mac the database does not list has none to keep).
                    guard !listed.contains(macID) || file.run("UPDATE mac SET saved_at = ?, total = ? WHERE id = ?",
                                                              [.real(list.savedAt.timeIntervalSinceReferenceDate), .int(list.total), .text(macID)])
                    else { return false }
                    continue
                }
                let ordered = Array(LiveSnapshot.listOrder(list.workspaces).prefix(Self.maxRowsPerMac))
                let first = Self.firstScreen(ordered)
                var stored = known[macID] ?? [:]
                if known[macID] == nil {
                    // Not saved in this run: what an earlier run left is there, its content unknown.
                    file.each("SELECT id, place, first, side FROM row WHERE mac = ?", [.text(macID)]) { row in
                        stored[row.text(0)] = Stored(hash: nil, place: row.int(1), side: row.isNull(3) ? nil : row.int(3), first: row.int(2) != 0)
                    }
                }
                var next: [String: Stored] = [:]
                next.reserveCapacity(ordered.count)
                for (place, row) in ordered.enumerated() {
                    // The same id twice in one Mac's list: the first one is the row.
                    guard next[row.id] == nil else { continue }
                    // The row's place in the Mac's own order has its own column: a workspace added,
                    // closed or moved renumbers every row after it, and none of those is written again.
                    var body = row
                    body.sidebarIndex = nil
                    // Its tabs and screens could not be read back from disk: the body stored earlier
                    // has them and stays; the Mac's next list gives the row again.
                    let lost = row.contentsLost
                    var now = Stored(hash: lost ? nil : body.hashValue, place: place, side: row.sidebarIndex, first: first.contains(place))
                    let old = stored[row.id]
                    let side: SQLiteFile.Value = row.sidebarIndex.map { .int($0) } ?? .null
                    if let old, lost || old.hash == now.hash {
                        if lost { now.hash = nil }
                        next[row.id] = now
                        guard old.place != now.place || old.first != now.first || old.side != now.side else { continue }
                        guard file.run("UPDATE row SET place = ?, first = ?, side = ? WHERE mac = ? AND id = ?",
                                       [.int(place), .int(now.first ? 1 : 0), side, .text(macID), .text(row.id)]) else { return false }
                        rowsMoved += 1
                    } else {
                        next[row.id] = now
                        guard let data = try? encoder.encode(body),
                              file.run("INSERT OR REPLACE INTO row(mac, id, place, first, side, body) VALUES(?, ?, ?, ?, ?, ?)",
                                       [.text(macID), .text(row.id), .int(place), .int(now.first ? 1 : 0), side, .blob(data)]) else { return false }
                        written += data.count
                        rowsWritten += 1
                    }
                }
                for id in stored.keys where next[id] == nil {
                    guard file.run("DELETE FROM row WHERE mac = ? AND id = ?", [.text(macID), .text(id)]) else { return false }
                }
                guard file.run("INSERT OR REPLACE INTO mac(id, saved_at, total, token) VALUES(?, ?, ?, ?)",
                               [.text(macID), .real(list.savedAt.timeIntervalSinceReferenceDate), .int(next.count),
                                .text(UUID().uuidString)]) else { return false }
                known[macID] = next
            }
            return true
        }
        if saved {
            account.rows = known
            account.head = head
            account.failures = 0
        } else {
            // Twice in a row: the file is taken for broken, and the next save starts a new one.
            account.failures += 1
            if account.failures >= 2 {
                accounts[accountID] = nil
                file.close()
                SQLiteFile.remove(at: databaseFile(accountID))
            }
            // What the database holds is no longer known: the next save looks, and writes every row.
            account.rows = [:]
            account.head = nil
            rowsWritten = 0
            rowsMoved = 0
            written = 0
        }
    }

    /// The places in `ordered` (list order) the first screen reads: the first `firstScreenRows`
    /// rows of the list as a cached Mac shows it (pins first) and of an offline Mac's fold (newest
    /// first, pins among the rest), so either list's first screen is read at launch.
    static func firstScreen(_ ordered: [Workspace]) -> Set<Int> {
        guard ordered.count > firstScreenRows else { return Set(ordered.indices) }
        var keep = Set(0..<firstScreenRows)
        keep.formUnion(LiveSnapshot.newestFirst(Array(ordered.indices), ordered).prefix(firstScreenRows))
        return keep
    }

    /// The bytes of the files in `folder`.
    private static func size(of folder: URL) -> Int {
        var bytes = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            bytes += ((try? FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path))?[.size] as? Int) ?? 0
        }
        return bytes
    }

    /// Waits for pending writes (tests).
    public func flush() {
        queue.sync {}
    }

    public func removeAll() {
        let directory = directory
        queue.async { [self] in
            for account in accounts.values { account.file.close() }
            accounts = [:]
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
