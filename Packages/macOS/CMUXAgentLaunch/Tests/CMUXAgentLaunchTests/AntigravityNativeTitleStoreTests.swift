import Foundation
import SQLite3
import Testing

@testable import CMUXAgentLaunch

struct AntigravityNativeTitleStoreTests {
    private enum FixtureError: Error {
        case database
    }

    @Test func readsTheNativeTitleForAnExactConversation() throws {
        let fixture = try makeDatabase(rows: [
            ("agy-session-1", "Cmux And Agy Terminal Tabs", "", 0),
            ("agy-session-2", "同步 Antigravity 标签页标题", "", 0),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let store = AntigravityNativeTitleStore(databasePath: fixture.database.path)
        #expect(store.title(forSessionId: "agy-session-1") == "Cmux And Agy Terminal Tabs")
        #expect(store.title(forSessionId: "agy-session-2") == "同步 Antigravity 标签页标题")
    }

    @Test func readsWALDatabaseWithoutSidecars() throws {
        let fixture = try makeDatabase(
            rows: [("agy-wal-closed", "WAL Closed Title", "", 0)],
            enableWAL: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        // Ensure sidecars are absent so the immutable URI read-only path is exercised.
        try? FileManager.default.removeItem(atPath: fixture.database.path + "-wal")
        try? FileManager.default.removeItem(atPath: fixture.database.path + "-shm")

        let store = AntigravityNativeTitleStore(databasePath: fixture.database.path)
        #expect(store.title(forSessionId: "agy-wal-closed") == "WAL Closed Title")
    }

    @Test func readsWALDatabaseWithActiveWriterSidecars() throws {
        let fixture = try makeDatabase(
            rows: [("agy-wal-live", "Initial Title", "", 0)],
            enableWAL: true
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        // Keep a writer connection open so -wal/-shm sidecars stay on disk with an uncheckpointed update.
        var writer: OpaquePointer?
        guard sqlite3_open(fixture.database.path, &writer) == SQLITE_OK, let writer else {
            throw FixtureError.database
        }
        defer { sqlite3_close(writer) }
        guard sqlite3_exec(writer, "PRAGMA wal_autocheckpoint = 0;", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(
                writer,
                "UPDATE conversation_summaries SET title = 'Live WAL Title' WHERE conversation_id = 'agy-wal-live';",
                nil,
                nil,
                nil
              ) == SQLITE_OK else {
            throw FixtureError.database
        }

        let store = AntigravityNativeTitleStore(databasePath: fixture.database.path)
        #expect(store.title(forSessionId: "agy-wal-live") == "Live WAL Title")
    }

    @Test func skipsSubagentConversations() throws {
        let fixture = try makeDatabase(rows: [
            ("child-by-parent", "Subagent Title", "parent-id", 0),
            ("child-by-depth", "Nested Title", "", 1),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let store = AntigravityNativeTitleStore(databasePath: fixture.database.path)
        #expect(store.title(forSessionId: "child-by-parent") == nil)
        #expect(store.title(forSessionId: "child-by-depth") == nil)
    }

    @Test(arguments: ["missing-session", "blank-title", ""])
    func returnsNilWhenTheTitleCannotBeResolved(sessionId: String) throws {
        let fixture = try makeDatabase(rows: [
            ("agy-session", "Valid Title", "", 0),
            ("blank-title", "   ", "", 0),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let store = AntigravityNativeTitleStore(databasePath: fixture.database.path)
        #expect(store.title(forSessionId: sessionId) == nil)

        let missingStore = AntigravityNativeTitleStore(
            databasePath: fixture.directory.appendingPathComponent("missing.db").path
        )
        #expect(missingStore.title(forSessionId: sessionId) == nil)
    }

    @Test func resolvesAppDataDirFromEnvOrArtifactDirectory() {
        #expect(
            AntigravityNativeTitleStore.appDataDir(
                fromEnvironment: ["ANTIGRAVITY_APP_DATA_DIR": "/tmp/custom-agy"],
                artifactDirectoryPath: "/tmp/other/brain/session-1"
            ) == "/tmp/custom-agy"
        )
        #expect(
            AntigravityNativeTitleStore.appDataDir(
                fromEnvironment: [:],
                artifactDirectoryPath: "/Users/example/.gemini/antigravity-cli/brain/session-1"
            ) == "/Users/example/.gemini/antigravity-cli"
        )
        #expect(
            AntigravityNativeTitleStore.appDataDir(fromEnvironment: [:], artifactDirectoryPath: nil) == nil
        )
    }

    private func makeDatabase(
        rows: [(id: String, title: String, parentId: String, nestingDepth: Int32)],
        enableWAL: Bool = false
    ) throws -> (directory: URL, database: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-agy-title-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("conversation_summaries.db")

        var connection: OpaquePointer?
        guard sqlite3_open(database.path, &connection) == SQLITE_OK, let connection else {
            throw FixtureError.database
        }
        defer { sqlite3_close(connection) }

        if enableWAL {
            guard sqlite3_exec(connection, "PRAGMA journal_mode = WAL;", nil, nil, nil) == SQLITE_OK else {
                throw FixtureError.database
            }
        }

        let schema = """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                nesting_depth INTEGER NOT NULL DEFAULT 0
            )
            """
        guard sqlite3_exec(connection, schema, nil, nil, nil) == SQLITE_OK else {
            throw FixtureError.database
        }

        let insertSQL = """
            INSERT INTO conversation_summaries
                (conversation_id, title, parent_conversation_id, nesting_depth)
            VALUES (?1, ?2, ?3, ?4)
            """
        let transient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
        for row in rows {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, insertSQL, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw FixtureError.database
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, row.id, -1, transient)
            sqlite3_bind_text(statement, 2, row.title, -1, transient)
            sqlite3_bind_text(statement, 3, row.parentId, -1, transient)
            sqlite3_bind_int(statement, 4, row.nestingDepth)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw FixtureError.database
            }
        }
        return (directory, database)
    }
}
