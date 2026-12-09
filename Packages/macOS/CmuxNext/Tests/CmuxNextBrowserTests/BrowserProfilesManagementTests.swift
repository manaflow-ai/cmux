import CmuxNextBrowser
import CmuxNextBrowserCore
import Foundation
import SQLite3
import Testing

/// Behavior tests for Browser Profiles management: rename, delete (including active-default guard),
/// set-default (including cascade & persistence), cookie/site stats SQLite reading, and Settings page RPCs.
@Suite("Browser Profiles Management")
struct BrowserProfilesManagementTests {
    @Test func renameUpdatesProfileNameAndValidatesBounds() throws {
        var book = BrowserProfileBook()
        let work = try book.create(name: "Work", color: "green", icon: nil)

        try book.rename(work.id, to: "  Client Work  ")
        #expect(book.record(work.id)?.name == "Client Work")

        #expect(throws: BrowserProfileBookError.invalidName) {
            try book.rename(work.id, to: "   ")
        }
        #expect(throws: BrowserProfileBookError.unknownProfile) {
            try book.rename("00000000-0000-4000-8000-000000000099", to: "Ghost")
        }
    }

    @Test func setDefaultPersistsAcrossCodableAndDrivesCascade() throws {
        var book = BrowserProfileBook()
        let work = try book.create(name: "Work", color: "green", icon: nil)
        let personal = try book.create(name: "Personal", color: "blue", icon: nil)

        #expect(book.effectiveDefaultProfileID == BrowserProfileRecord.defaultID)

        try book.setDefault(work.id)
        #expect(book.effectiveDefaultProfileID == work.id)

        // Cascade honors appDefault below explicit/workspace/room and above built-in default.
        let known: (String) -> Bool = { book.contains($0) }
        #expect(BrowserProfileCascade.resolve(explicit: nil, workspace: nil, room: nil, appDefault: book.effectiveDefaultProfileID, known: known) == work.id)
        #expect(BrowserProfileCascade.resolve(explicit: nil, workspace: personal.id, room: nil, appDefault: book.effectiveDefaultProfileID, known: known) == personal.id)
        #expect(BrowserProfileCascade.resolve(explicit: personal.id, workspace: nil, room: nil, appDefault: book.effectiveDefaultProfileID, known: known) == personal.id)
        #expect(BrowserProfileCascade.source(tabProfile: work.id, workspace: nil, room: nil, appDefault: book.effectiveDefaultProfileID, known: known) == .builtIn)
        #expect(BrowserProfileCascade.source(tabProfile: BrowserProfileRecord.defaultID, workspace: nil, room: nil, appDefault: book.effectiveDefaultProfileID, known: known) == .tab)

        // Codable round-trip preserves defaultProfileID.
        let encoded = try JSONEncoder().encode(book)
        let decoded = try JSONDecoder().decode(BrowserProfileBook.self, from: encoded)
        #expect(decoded.effectiveDefaultProfileID == work.id)

        // Resetting back to built-in default clears defaultProfileID cleanly.
        try book.setDefault(BrowserProfileRecord.defaultID)
        #expect(book.effectiveDefaultProfileID == BrowserProfileRecord.defaultID)
        #expect(book.defaultProfileID == nil)

        #expect(throws: BrowserProfileBookError.unknownProfile) {
            try book.setDefault("00000000-0000-4000-8000-000000000099")
        }
    }

    @Test func deleteRemovesNonDefaultProfileAndProtectsDefaultAndActiveDefault() throws {
        var book = BrowserProfileBook()
        let work = try book.create(name: "Work", color: "green", icon: nil)
        let staging = try book.create(name: "Staging", color: "purple", icon: nil)

        // Cannot delete built-in default.
        #expect(throws: BrowserProfileBookError.defaultProfile) {
            try book.delete(BrowserProfileRecord.defaultID)
        }

        // Cannot delete whichever profile is currently set as default.
        try book.setDefault(work.id)
        #expect(throws: BrowserProfileBookError.defaultProfile) {
            try book.delete(work.id)
        }

        // Non-default profile deletes cleanly and enters pendingCleanup.
        try book.delete(staging.id)
        #expect(!book.contains(staging.id))
        #expect(book.pendingCleanup.contains(staging.id))

        // After switching default away from Work, Work can now be deleted.
        try book.setDefault(BrowserProfileRecord.defaultID)
        try book.delete(work.id)
        #expect(!book.contains(work.id))
    }

    @Test func cookieStatsReadsUnexpiredChromiumCookiesAndGroupsRegistrableSites() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cmux-cookie-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appending(path: "Cookies", directoryHint: .notDirectory)
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureMicros = Int64((now.timeIntervalSince1970 + 3600 + 11_644_473_600) * 1_000_000)
        let pastMicros = Int64((now.timeIntervalSince1970 - 3600 + 11_644_473_600) * 1_000_000)

        let setupSQL = """
        CREATE TABLE cookies (host_key TEXT, has_expires INTEGER, expires_utc INTEGER);
        INSERT INTO cookies VALUES ('.github.com', 1, \(futureMicros));
        INSERT INTO cookies VALUES ('api.github.com', 1, \(futureMicros));
        INSERT INTO cookies VALUES ('.github.com', 0, 0);
        INSERT INTO cookies VALUES ('linear.app', 1, \(futureMicros));
        INSERT INTO cookies VALUES ('expired.example.com', 1, \(pastMicros));
        """
        #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)

        let domains = BrowserProfileCookieStats.readChromiumCookieDomains(inProfileDirectory: dir, now: now)
        let summary = BrowserProfileCookieSummary.summarize(domains: domains)

        #expect(summary.cookieCount == 4)
        #expect(summary.siteCount == 2)
        #expect(summary.sites == ["github.com", "linear.app"])
    }
}
