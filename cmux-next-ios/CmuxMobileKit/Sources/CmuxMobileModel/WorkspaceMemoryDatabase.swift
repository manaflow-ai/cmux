import Foundation
#if canImport(OSLog)
import OSLog
#endif

private let log = Logger(subsystem: "dev.cmux.mobile", category: "workspace-memory")

/// What this iPhone remembers about its workspaces between launches, in one SQLite database
/// (`SQLiteFile`, as the Workspaces cache is): the tab last open in each workspace, per account
/// (`TabMemory`), and this phone's fold of each workspace group (`WorkspaceGroupFolds`).
///
/// Both grow with the workspace list, and each was one dictionary in `UserDefaults`, written whole
/// each time a tab came on screen or a group was seen for the first time. Preferences are no place for that (verify/persistence.md): a
/// write there encodes the whole value on the calling thread, the system rewrites the whole
/// preferences file, and every observer of the preferences is told. Here a change is one row,
/// written off the calling thread on `queue`; a launch reads the rows once.
///
/// The format is versioned (`PRAGMA user_version`). A database of another version, or one that
/// is not a database, is deleted and made again: what it held is view state, and the list works
/// without it. One that cannot be read just now (the phone not unlocked since its restart) is
/// left as it is.
public final class WorkspaceMemoryDatabase: @unchecked Sendable { // crash-allow: `file` and `turn` are used on `queue` only
    public static let formatVersion = 1
    /// The last tabs kept per account at most. Past it, the ones opened longest ago go.
    public static let lastTabCap = 20_000

    /// The group folds kept at most. Past it, the ones changed longest ago go.
    public static let groupFoldCap = 20_000

    /// One statement each (a prepared statement runs only its first). A table added within a
    /// version is made when a database lacks it: an older build of the same version leaves it as
    /// it is.
    private static let schema = [
        """
        CREATE TABLE IF NOT EXISTS last_tab(account TEXT NOT NULL, workspace TEXT NOT NULL, tab TEXT NOT NULL,
        at INTEGER NOT NULL, PRIMARY KEY(account, workspace)) WITHOUT ROWID
        """,
        """
        CREATE TABLE IF NOT EXISTS group_fold(mac TEXT NOT NULL, grp TEXT NOT NULL, collapsed INTEGER NOT NULL,
        at INTEGER NOT NULL, PRIMARY KEY(mac, grp)) WITHOUT ROWID
        """,
    ]

    private let url: URL
    private let lastTabCap: Int
    private let groupFoldCap: Int
    private let queue = DispatchQueue(label: "dev.cmux.mobile.workspace-memory", qos: .utility)
    /// On `queue` only.
    private var file: SQLiteFile?
    /// Counts the last tabs written, so the ones opened longest ago can be told. On `queue` only.
    private var turn = 0
    /// Counts the group folds written, the same way. On `queue` only.
    private var foldTurn = 0

    public init(url: URL, lastTabCap: Int = WorkspaceMemoryDatabase.lastTabCap,
                groupFoldCap: Int = WorkspaceMemoryDatabase.groupFoldCap) {
        self.url = url
        self.lastTabCap = max(1, lastTabCap)
        self.groupFoldCap = max(1, groupFoldCap)
    }

    /// The app's database.
    public static let standard: WorkspaceMemoryDatabase = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appending(path: "cmux-mobile-workspace-memory", directoryHint: .isDirectory)
        return WorkspaceMemoryDatabase(url: directory.appending(path: "memory.sqlite"))
    }()

    // MARK: The last tab per workspace

    /// The account's last tabs by workspace id, read where it is called (a launch reads it once).
    /// Past the cap, the ones opened longest ago are removed first.
    public func lastTabs(account: String) -> [String: String] {
        queue.sync { () -> [String: String] in
            guard let file = open() else { return [:] }
            let count = file.first("SELECT COUNT(*) FROM last_tab WHERE account = ?", [.text(account)]) { $0.int(0) } ?? 0
            if count > lastTabCap {
                file.run("""
                    DELETE FROM last_tab WHERE account = ?1 AND workspace IN
                    (SELECT workspace FROM last_tab WHERE account = ?1 ORDER BY at LIMIT ?2)
                    """, [.text(account), .int(count - lastTabCap)])
            }
            var tabs: [String: String] = [:]
            file.each("SELECT workspace, tab FROM last_tab WHERE account = ?", [.text(account)]) { row in
                tabs[row.text(0)] = row.text(1)
            }
            return tabs
        }
    }

    /// Remembers `tab` as the workspace's last for the account (nil: forgets it). One row, written
    /// off the calling thread.
    public func setLastTab(_ tab: String?, workspace: String, account: String) {
        queue.async { [self] in
            guard let file = open() else { return }
            let written: Bool
            if let tab {
                turn += 1
                written = file.run("INSERT OR REPLACE INTO last_tab(account, workspace, tab, at) VALUES(?, ?, ?, ?)",
                                   [.text(account), .text(workspace), .text(tab), .int(turn)])
            } else {
                written = file.run("DELETE FROM last_tab WHERE account = ? AND workspace = ?", [.text(account), .text(workspace)])
            }
            if !written { failed(file) }
        }
    }

    /// Last tabs an older build kept elsewhere, added where the account has none for the
    /// workspace. False when they could not be written: they stay where they were.
    public func addLastTabs(_ tabs: [String: String], account: String) -> Bool {
        queue.sync { () -> Bool in
            guard let file = open() else { return false }
            var next = turn
            let written = file.transaction { () -> Bool in
                for (workspace, tab) in tabs {
                    next += 1
                    guard file.run("INSERT OR IGNORE INTO last_tab(account, workspace, tab, at) VALUES(?, ?, ?, ?)",
                                   [.text(account), .text(workspace), .text(tab), .int(next)]) else { return false }
                }
                return true
            }
            if written { turn = next } else { failed(file) }
            return written
        }
    }

    /// The account is deleted: its last tabs go.
    public func forgetLastTabs(account: String) {
        queue.async { [self] in
            guard let file = open() else { return }
            if !file.run("DELETE FROM last_tab WHERE account = ?", [.text(account)]) { failed(file) }
        }
    }

    // MARK: The group folds

    /// Every group fold kept, by `"<mac>/<group>"` (`WorkspaceGroupFolds.key`), read where it is
    /// called (a launch reads it once). Past the cap, the ones changed longest ago are removed first.
    public func groupFolds() -> [String: Bool] {
        queue.sync { () -> [String: Bool] in
            guard let file = open() else { return [:] }
            let count = file.first("SELECT COUNT(*) FROM group_fold") { $0.int(0) } ?? 0
            if count > groupFoldCap {
                file.run("""
                    DELETE FROM group_fold WHERE (mac, grp) IN
                    (SELECT mac, grp FROM group_fold ORDER BY at LIMIT ?)
                    """, [.int(count - groupFoldCap)])
            }
            var folds: [String: Bool] = [:]
            file.each("SELECT mac, grp, collapsed FROM group_fold") { row in
                folds[WorkspaceGroupFolds.key(macID: row.text(0), groupID: row.text(1))] = row.int(2) != 0
            }
            return folds
        }
    }

    /// Keeps each fold, one row a group, written off the calling thread in one transaction.
    public func setGroupFolds(_ folds: [(macID: String, groupID: String, collapsed: Bool)]) {
        guard !folds.isEmpty else { return }
        queue.async { [self] in
            guard let file = open() else { return }
            var next = foldTurn
            let written = file.transaction { () -> Bool in
                for fold in folds {
                    next += 1
                    guard file.run("INSERT OR REPLACE INTO group_fold(mac, grp, collapsed, at) VALUES(?, ?, ?, ?)",
                                   [.text(fold.macID), .text(fold.groupID), .int(fold.collapsed ? 1 : 0), .int(next)]) else { return false }
                }
                return true
            }
            if written { foldTurn = next } else { failed(file) }
        }
    }

    /// Folds an older build kept elsewhere, added where there is none for the group. False when
    /// they could not be written: they stay where they were.
    public func addGroupFolds(_ folds: [(macID: String, groupID: String, collapsed: Bool)]) -> Bool {
        queue.sync { () -> Bool in
            guard let file = open() else { return false }
            var next = foldTurn
            let written = file.transaction { () -> Bool in
                for fold in folds {
                    next += 1
                    guard file.run("INSERT OR IGNORE INTO group_fold(mac, grp, collapsed, at) VALUES(?, ?, ?, ?)",
                                   [.text(fold.macID), .text(fold.groupID), .int(fold.collapsed ? 1 : 0), .int(next)]) else { return false }
                }
                return true
            }
            if written { foldTurn = next } else { failed(file) }
            return written
        }
    }

    /// Every group fold goes (a deleted account; a UI test's fresh launch), off the calling
    /// thread; a later read waits for it.
    public func forgetGroupFolds() {
        queue.async { [self] in
            guard let file = open() else { return }
            if !file.run("DELETE FROM group_fold") { failed(file) }
        }
    }

    // MARK: The file

    /// Waits for the writes asked for so far (tests).
    public func flush() {
        queue.sync {}
    }

    /// The open database, made with its table when it is not there. On `queue`.
    private func open() -> SQLiteFile? {
        if let file { return file }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // One that nothing can read is deleted, and a new one made in its place.
        for _ in 0..<2 {
            guard let opened = SQLiteFile(url: url) else { return nil }
            let version = opened.version
            let known = version == Self.formatVersion || version == 0
            if known, Self.schema.allSatisfy({ opened.run($0) }) {
                if version == 0 { opened.version = Self.formatVersion }
                turn = opened.first("SELECT COALESCE(MAX(at), 0) FROM last_tab") { $0.int(0) } ?? 0
                foldTurn = opened.first("SELECT COALESCE(MAX(at), 0) FROM group_fold") { $0.int(0) } ?? 0
                file = opened
                return opened
            }
            // Another version, or not a database. One that could not be read just now (the phone
            // not unlocked since its restart) is left for the next call.
            let unusable = opened.isDamaged || (version >= 0 && !known)
            opened.close()
            guard unusable else { return nil }
            log.error("workspace memory database: version \(version, privacy: .public) or damaged, deleted")
            SQLiteFile.remove(at: url)
        }
        return nil
    }

    /// A write failed. A damaged database is deleted: the next call makes a new one.
    private func failed(_ file: SQLiteFile) {
        guard file.isDamaged else {
            log.error("workspace memory database: a write failed")
            return
        }
        log.error("workspace memory database: damaged, deleted")
        file.close()
        self.file = nil
        SQLiteFile.remove(at: url)
    }
}
