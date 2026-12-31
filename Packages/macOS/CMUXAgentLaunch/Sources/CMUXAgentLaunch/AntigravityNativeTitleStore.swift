import Foundation
import SQLite3

/// Reads Antigravity's native conversation title from `conversation_summaries.db`.
public struct AntigravityNativeTitleStore: Sendable {
    private let databasePath: String

    /// Creates a title store for the Antigravity data directory at `appDataDir`.
    public init(appDataDir: String? = nil) {
        self.databasePath = Self.databasePath(forAppDataDir: appDataDir)
    }

    /// Creates a title store for a deterministic SQLite database path.
    init(databasePath: String) {
        self.databasePath = databasePath
    }

    /// Returns the non-empty title for a top-level Antigravity conversation, or
    /// `nil` when the database, row, or title is unavailable or belongs to a
    /// nested subagent conversation.
    public func title(forSessionId sessionId: String) -> String? {
        let normalizedSessionId = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSessionId.isEmpty else { return nil }
        guard FileManager.default.fileExists(atPath: databasePath) else { return nil }

        guard let database = openReadOnlyDatabase() else {
            return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 250)

        var statement: OpaquePointer?
        let query = """
            SELECT title, parent_conversation_id, nesting_depth
            FROM conversation_summaries
            WHERE conversation_id = ?1
            LIMIT 1
            """
        let hasParentColumns: Bool
        if sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK {
            hasParentColumns = true
        } else {
            sqlite3_finalize(statement)
            statement = nil
            let fallbackQuery = "SELECT title FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1"
            guard sqlite3_prepare_v2(database, fallbackQuery, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                return nil
            }
            hasParentColumns = false
        }
        guard let statement else { return nil }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, normalizedSessionId, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }

        if hasParentColumns {
            if let parentBytes = sqlite3_column_text(statement, 1) {
                let parentId = String(cString: parentBytes).trimmingCharacters(in: .whitespacesAndNewlines)
                if !parentId.isEmpty { return nil }
            }
            if sqlite3_column_int(statement, 2) > 0 {
                return nil
            }
        }

        guard let titleBytes = sqlite3_column_text(statement, 0) else {
            return nil
        }
        let title = String(cString: titleBytes).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    /// Opens `conversation_summaries.db` read-only while handling WAL mode
    /// cleanly both while Antigravity is running (`-wal`/`-shm` sidecars exist)
    /// and when it is idle (no sidecars, where a plain read-only open cannot
    /// create `-shm` and requires `immutable=1`).
    private func openReadOnlyDatabase() -> OpaquePointer? {
        let fm = FileManager.default
        let hasSidecar = fm.fileExists(atPath: databasePath + "-wal")
            || fm.fileExists(atPath: databasePath + "-shm")

        if hasSidecar {
            return openSQLite(path: databasePath, flags: SQLITE_OPEN_READONLY)
        }

        let immutableURI = Self.readOnlyImmutableURI(forPath: databasePath)
        if let database = openSQLite(path: immutableURI, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI) {
            return database
        }
        return openSQLite(path: databasePath, flags: SQLITE_OPEN_READONLY)
    }

    private func openSQLite(path: String, flags: Int32) -> OpaquePointer? {
        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, flags, nil) == SQLITE_OK,
              let database else {
            sqlite3_close(database)
            return nil
        }
        return database
    }

    private static func readOnlyImmutableURI(forPath path: String) -> String {
        let encoded = path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(encoded)?mode=ro&immutable=1"
    }

    /// Resolves the `conversation_summaries.db` path for an Antigravity data directory.
    public static func appDataDir(
        fromEnvironment env: [String: String],
        artifactDirectoryPath: String? = nil
    ) -> String? {
        if let configured = env["ANTIGRAVITY_APP_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            return configured
        }
        if let artifactDirectoryPath = artifactDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !artifactDirectoryPath.isEmpty {
            let standardized = (artifactDirectoryPath as NSString).standardizingPath
            let components = URL(fileURLWithPath: standardized).pathComponents
            if let brainIndex = components.lastIndex(of: "brain"), brainIndex > 0 {
                let prefix = components[..<brainIndex]
                let resolved = NSString.path(withComponents: Array(prefix))
                if !resolved.isEmpty {
                    return resolved
                }
            }
        }
        return nil
    }

    private static func databasePath(forAppDataDir appDataDir: String?) -> String {
        let trimmed = appDataDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let root = (trimmed.isEmpty ? "~/.gemini/antigravity-cli" : trimmed) as NSString
        return URL(fileURLWithPath: root.expandingTildeInPath, isDirectory: true)
            .appendingPathComponent("conversation_summaries.db", isDirectory: false)
            .path
    }
}
