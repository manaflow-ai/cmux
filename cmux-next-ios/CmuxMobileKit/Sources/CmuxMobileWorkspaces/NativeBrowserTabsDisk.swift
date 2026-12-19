#if os(iOS)
import CmuxMobileModel
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// Where `NativeBrowserTabs` keeps what it remembers between launches: the pages shown on this
/// iPhone, the tabs placed under the Open New Pages choice of now (and that choice), the tabs the
/// person put somewhere themselves, and the Macs it has listed tabs of.
///
/// They were three values in `UserDefaults`, each written whole and at once when one tab changed.
/// Two of them grow with the Macs' open browser tabs, and preferences are no place for that: a
/// write encodes the whole value where it is made, the preferences daemon rewrites the whole
/// preferences file, and every observer of the preferences is told. On an iPhone 17 Pro Max whose
/// Mac had over 3,000 browser tabs (2026-12-07) the placed list, 2,000 strings and 143 KB, was
/// written 1,291 times in 21 s while the Workspaces list scrolled: 3 ms of the main thread each
/// (49 ms at worst), and the daemon rewrote the 611 KB file each time, at a third of a core.
///
/// They are rows of a SQLite database now (`SQLiteFile`, as the Workspaces cache is): a tab that
/// changes is one row written, off the main thread, no more often than `pace`. Nothing that grows
/// with the tabs goes to the preferences.
struct NativeBrowserTabsDisk: Sendable {
    /// Everything kept, as a launch reads it.
    struct Saved: Equatable, Sendable {
        var entries: [String: NativeBrowserTabs.Entry] = [:]
        /// Each placed tab with the turn it was last seen in (the lowest was not seen for longest).
        var placed: [String: UInt64] = [:]
        var seededMacs: Set<String> = []
        /// Where the person put tabs themselves (Open on iPhone, Mirror from Mac, a page browsed here).
        var chosen: [String: BrowserPagePlacement.Target] = [:]
        /// The Open New Pages choice the placed tabs were placed under (nil: a build before it was kept).
        var placedUnder: BrowserOpenDefault?
    }

    struct Loaded: Sendable {
        var saved = Saved()
        /// It came from where an older build kept it: all of it still has to be written here.
        var unsaved = false
        /// The database holds it, and an older build's copy is still in the preferences.
        var leftover = false
    }

    /// The rows that changed since the last write, as they are now.
    struct Changes: Sendable {
        var entries: [(key: String, entry: NativeBrowserTabs.Entry)] = []
        var entriesGone: [String] = []
        var placed: [(key: String, seen: UInt64)] = []
        var placedGone: [String] = []
        var macs: [String] = []
        var chosen: [(key: String, target: BrowserPagePlacement.Target)] = []
        var chosenGone: [String] = []
        var placedUnder: BrowserOpenDefault?
    }

    enum Outcome: Sendable {
        case saved
        /// Not written (the phone not unlocked since its restart, no room): the rows wait.
        case failed
        /// The database could not be read by anything and is deleted: every row is to be written again.
        case lost
    }

    var load: @Sendable () -> Loaded
    var save: @Sendable (Changes) -> Outcome
    /// Removes what an older build kept in the preferences. Called on the main thread (a change of
    /// the preferences is told to its observers where it is made), once the database holds it.
    var clearOlder: @Sendable () -> Void = {}
    /// The least time between two writes, which then run off the main thread. Nil: each change is
    /// written at once, where it was made (tests).
    var pace: Duration?

    /// Kept for this run only (tests, demos).
    static let unsaved = NativeBrowserTabsDisk(load: { Loaded() }, save: { _ in .saved }, pace: nil)

    /// The database at `url`. The first launch with it takes what an older build left in `older`
    /// and removes it from there once the database holds it: the preferences file is small again,
    /// and an older build installed over this one finds no Mac it has listed, so it leaves every
    /// open tab where it is instead of placing each one again.
    static func database(_ url: URL, olderIn older: UserDefaults? = nil, pace: Duration? = nil) -> NativeBrowserTabsDisk {
        let database = Database(url: url)
        nonisolated(unsafe) let older = older // UserDefaults is thread-safe
        return NativeBrowserTabsDisk(
            load: {
                switch database.read() {
                case .rows(let saved):
                    return Loaded(saved: saved, leftover: older.map { defaults in olderKeys.contains { defaults.object(forKey: $0) != nil } } ?? false)
                case .unreadable:
                    // Nothing is read, nothing is taken from an older build: every Mac is listed as
                    // if for the first time, so its open tabs stay where they are, and the rows on
                    // disk stay too (a write changes only the rows it names).
                    return Loaded()
                case .absent:
                    let saved = older.map { read($0) } ?? Saved()
                    return Loaded(saved: saved, unsaved: saved != Saved())
                }
            },
            save: { database.write($0) },
            clearOlder: {
                guard let older else { return }
                for key in olderKeys where older.object(forKey: key) != nil { older.removeObject(forKey: key) }
            },
            pace: pace)
    }

    /// The app's database.
    static var standardURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "cmux-mobile-browser", directoryHint: .isDirectory).appending(path: "tabs.sqlite")
    }

    // MARK: What builds before the database kept (read once, never written)

    static let olderEntriesKey = "cmuxMobile.browser.nativeTabs"
    static let olderPlacedKey = "cmuxMobile.browser.placedTabs"
    static let olderSeededKey = "cmuxMobile.browser.placedMacs"
    static let olderKeys = [olderEntriesKey, olderPlacedKey, olderSeededKey]

    /// The pages as JSON, the placed tabs oldest first, the Macs listed.
    private static func read(_ defaults: UserDefaults) -> Saved {
        let entries = defaults.data(forKey: olderEntriesKey).flatMap { try? JSONDecoder().decode([String: NativeBrowserTabs.Entry].self, from: $0) }
        var placed: [String: UInt64] = [:]
        for (turn, key) in (defaults.stringArray(forKey: olderPlacedKey) ?? []).enumerated() { placed[key] = UInt64(turn) + 1 }
        return Saved(entries: entries ?? [:], placed: placed, seededMacs: Set(defaults.stringArray(forKey: olderSeededKey) ?? []))
    }
}

/// The database: a table of the pages shown on this iPhone, one of the placed tabs, one of the
/// Macs listed. One connection, used by one thread at a time (`lock`): the launch reads on the
/// thread that makes the store, the writes come one after the other from the store's one writer.
///
/// The format is versioned (`PRAGMA user_version`). The version is set by the first write, in the
/// same transaction as its rows: a database that carries it holds everything an older build kept,
/// so a launch that was stopped before that write takes it from the older build's place again.
/// A database of another version, or one that is not a database, is deleted.
private final class Database: @unchecked Sendable {
    static let formatVersion = 1

    enum Read {
        case rows(NativeBrowserTabsDisk.Saved)
        /// No database, or one never written.
        case absent
        /// It is there and cannot be read just now (the phone not unlocked since its restart).
        case unreadable
    }

    private static let schema = [
        "CREATE TABLE IF NOT EXISTS page(key TEXT PRIMARY KEY, url TEXT, browsed INTEGER NOT NULL, by_rule INTEGER, hand_off INTEGER) WITHOUT ROWID",
        "CREATE TABLE IF NOT EXISTS placed(key TEXT PRIMARY KEY, seen INTEGER NOT NULL) WITHOUT ROWID",
        "CREATE TABLE IF NOT EXISTS mac(id TEXT PRIMARY KEY) WITHOUT ROWID",
    ] + added

    /// Tables added after version 1, made where missing: a database an earlier build wrote reads
    /// as having none of their rows, and an earlier build reading this one never looks at them.
    private static let added = [
        "CREATE TABLE IF NOT EXISTS chosen(key TEXT PRIMARY KEY, target TEXT NOT NULL) WITHOUT ROWID",
        "CREATE TABLE IF NOT EXISTS rule(name TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID",
    ]

    private let url: URL
    private let lock = NSLock()
    private var file: SQLiteFile?
    /// The open database was never written: its first write makes the tables and sets the version.
    private var fresh = false

    init(url: URL) { self.url = url }

    func read() -> Read {
        lock.withLock { () -> Read in
            guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
            guard let opened = SQLiteFile(url: url, create: false) else { return .unreadable }
            let version = opened.version
            guard version == Self.formatVersion else { return discard(opened, version: version) ? .absent : .unreadable }
            var saved = NativeBrowserTabsDisk.Saved()
            let pages = opened.each("SELECT key, url, browsed, by_rule, hand_off FROM page") { row in
                saved.entries[row.text(0)] = NativeBrowserTabs.Entry(
                    url: row.isNull(1) ? nil : row.text(1), browsed: row.int(2) != 0,
                    byRule: row.isNull(3) ? nil : row.int(3) != 0, handOff: row.isNull(4) ? nil : row.int(4) != 0)
            }
            let placed = opened.each("SELECT key, seen FROM placed") { row in
                saved.placed[row.text(0)] = UInt64(max(0, row.int(1)))
            }
            let macs = opened.each("SELECT id FROM mac") { row in
                saved.seededMacs.insert(row.text(0))
            }
            let added = Self.added.allSatisfy { opened.run($0) }
            let chosen = added && opened.each("SELECT key, target FROM chosen") { row in
                if let target = BrowserPagePlacement.Target(rawValue: row.text(1)) { saved.chosen[row.text(0)] = target }
            }
            let rule = added && opened.each("SELECT value FROM rule WHERE name = 'placedUnder'") { row in
                saved.placedUnder = BrowserOpenDefault(rawValue: row.text(0))
            }
            guard pages, placed, macs, chosen, rule else { return discard(opened, version: version) ? .absent : .unreadable }
            file = opened
            return .rows(saved)
        }
    }

    func write(_ changes: NativeBrowserTabsDisk.Changes) -> NativeBrowserTabsDisk.Outcome {
        lock.withLock { () -> NativeBrowserTabsDisk.Outcome in
            guard let file = open() else { return .failed }
            let setsUp = fresh
            let written = file.transaction {
                if setsUp {
                    guard Self.schema.allSatisfy({ file.run($0) }) else { return false }
                    file.version = Self.formatVersion
                    guard file.version == Self.formatVersion else { return false }
                } else if !changes.chosen.isEmpty || !changes.chosenGone.isEmpty || changes.placedUnder != nil {
                    guard Self.added.allSatisfy({ file.run($0) }) else { return false }
                }
                for (key, entry) in changes.entries {
                    guard file.run("INSERT OR REPLACE INTO page(key, url, browsed, by_rule, hand_off) VALUES(?, ?, ?, ?, ?)",
                                   [.text(key), Self.text(entry.url), .int(entry.browsed ? 1 : 0),
                                    Self.flag(entry.byRule), Self.flag(entry.handOff)]) else { return false }
                }
                for key in changes.entriesGone {
                    guard file.run("DELETE FROM page WHERE key = ?", [.text(key)]) else { return false }
                }
                for (key, seen) in changes.placed {
                    guard file.run("INSERT OR REPLACE INTO placed(key, seen) VALUES(?, ?)", [.text(key), .int(Int(clamping: seen))]) else { return false }
                }
                for key in changes.placedGone {
                    guard file.run("DELETE FROM placed WHERE key = ?", [.text(key)]) else { return false }
                }
                for id in changes.macs {
                    guard file.run("INSERT OR IGNORE INTO mac(id) VALUES(?)", [.text(id)]) else { return false }
                }
                for (key, target) in changes.chosen {
                    guard file.run("INSERT OR REPLACE INTO chosen(key, target) VALUES(?, ?)", [.text(key), .text(target.rawValue)]) else { return false }
                }
                for key in changes.chosenGone {
                    guard file.run("DELETE FROM chosen WHERE key = ?", [.text(key)]) else { return false }
                }
                if let placedUnder = changes.placedUnder {
                    guard file.run("INSERT OR REPLACE INTO rule(name, value) VALUES('placedUnder', ?)", [.text(placedUnder.rawValue)]) else { return false }
                }
                return true
            }
            if written {
                fresh = false
                return .saved
            }
            guard file.isDamaged else {
                log.error("browser tabs database: a write failed, its rows wait for the next one")
                return .failed
            }
            log.error("browser tabs database: damaged, deleted; every row is written again")
            file.close()
            self.file = nil
            SQLiteFile.remove(at: url)
            return .lost
        }
    }

    private static func flag(_ value: Bool?) -> SQLiteFile.Value {
        guard let value else { return .null }
        return .int(value ? 1 : 0)
    }

    private static func text(_ value: String?) -> SQLiteFile.Value {
        guard let value else { return .null }
        return .text(value)
    }

    /// The open database, made when it is not there. Under `lock`.
    private func open() -> SQLiteFile? {
        if let file { return file }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // One that nothing can read is deleted, and a new one made in its place.
        for _ in 0..<2 {
            guard let opened = SQLiteFile(url: url) else { return nil }
            let version = opened.version
            if version == Self.formatVersion || version == 0 {
                fresh = version == 0
                file = opened
                return opened
            }
            guard discard(opened, version: version) else { return nil }
        }
        return nil
    }

    /// Closes `opened`, which this build cannot use. True when nothing can (another version, not a
    /// database, never written): it is deleted. False when it could not be read just now: it stays.
    private func discard(_ opened: SQLiteFile, version: Int) -> Bool {
        let unusable = opened.isDamaged || (version >= 0 && version != Self.formatVersion)
        opened.close()
        guard unusable else { return false }
        if version != 0 { log.error("browser tabs database: version \(version, privacy: .public) or damaged, deleted") }
        SQLiteFile.remove(at: url)
        return true
    }
}
#endif
