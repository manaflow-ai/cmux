import Foundation
import SQLite3
import Testing
@testable import CmuxNextBrowser

/// Two NIGHTLY updates in a row changed the Safe Storage key Chromium reads, and Chromium deleted every cookie it could
/// not decrypt, with no copy from before the launch. Each new version now copies the stores first.
@Suite struct CEFStoreBackupTests {
    /// Updates across versions: a build that reads another key loses the cookies, and the copy its launch took first
    /// holds each one byte for byte. A relaunch of the same version takes no copy.
    @Test func aKeyChangeAtAnUpdateLeavesACopyOfEveryCookie() throws {
        let (support, root) = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let cookies = try Self.store(root, "Profile-1", rows: ["a.example": "v10-a", "b.example": "v11-b"])
        try Self.launch(root, version: "1", reads: "v1")  // v10 and v11 both decrypt
        let before = try Self.rows(cookies)
        try Self.launch(root, version: "2", reads: "v10")  // the "v11" cookie is deleted on load
        #expect(try Self.rows(cookies) == ["a.example": "v10-a"])
        let copy = try #require(Self.copies(support).last)
        #expect(copy.hasSuffix("-before-2"))
        #expect(try Self.rows(support.appending(path: "Chromium Backups/\(copy)/Profile-1/Cookies")) == before)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "2") == .sameVersion)
        #expect(Self.copies(support).count == 2)
    }

    /// A loss noticed days and several nightlies later still has its copy; a month on, the newest 3 are left, also
    /// when no new version came. A folder this type did not name is never removed.
    @Test func copiesStayTwoWeeksAndTheNewestThreeStayLonger() throws {
        let (support, root) = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        _ = try Self.store(root, "Profile-1", rows: [:])
        let mine = support.appending(path: "Chromium Backups/kept by hand")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        let start = Date(timeIntervalSince1970: 1_800_000_000), day: TimeInterval = 86400
        for index in 0 ..< 6 { _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "n\(index)", now: start + Double(index) * day) }
        #expect(Self.copies(support).count == 6)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "n5", now: start + 40 * day) == .sameVersion)
        #expect(Self.copies(support).map { $0.components(separatedBy: "-before-")[1] } == ["n3", "n4", "n5"])
        #expect(FileManager.default.fileExists(atPath: mine.path))
    }

    /// A copy that cannot finish leaves no folder and no version mark: the next launch copies again. A folder of the
    /// same name that is already there is never removed.
    @Test func aFailedCopyLeavesNoFolder() throws {
        let (support, root) = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        _ = try Self.store(root, "Profile-1", rows: [:])
        let locked = try Self.store(root, "Profile-2", rows: [:])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let other = support.appending(path: "Chromium Backups/\(now.formatted(Self.stamp))-before-1/Profile-9")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "1", now: now) == .failed)
        #expect(FileManager.default.fileExists(atPath: other.path))
        try FileManager.default.removeItem(at: other.deletingLastPathComponent())
        // An unreadable store file fails the copy halfway: no folder is left.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }
        if getuid() != 0 {
            #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "1", now: now + 1) == .failed)
            #expect(Self.copies(support).isEmpty)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "1", now: now + 2) == .copied(
            folder: (now + 2).formatted(Self.stamp) + "-before-1", files: 2))
    }

    /// 0700 folders; cleared cookies and a deleted profile leave the copies; other files and profiles stay.
    @Test func theCopiesAreThisUsersAndFollowItsDeletes() throws {
        let (support, root) = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let id = UUID().uuidString.lowercased(), deleted = "Profile-" + id.uppercased()
        for profile in ["Profile-1", "Profile-2", deleted] { _ = try Self.store(root, profile, rows: [:]) }
        FileManager.default.createFile(atPath: root.appending(path: "Profile-1/Login Data").path, contents: Data("x".utf8))
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "1")
        let copy = support.appending(path: "Chromium Backups/\(try #require(Self.copies(support).first))")
        for folder in [copy.deletingLastPathComponent(), copy, copy.appending(path: "Profile-1")] {
            #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
        }
        CEFStoreBackup.forgetCookies(profileDirectory: "Profile-1", root: root)
        #expect(BrowserProfileStorageCleanup(chromiumRoot: root).removeChromiumData(for: [id]) == [id])
        let exists = { (path: String) in FileManager.default.fileExists(atPath: copy.appending(path: path).path) }
        #expect(!exists("Profile-1/Cookies") && exists("Profile-1/Login Data") && exists("Profile-2/Cookies") && !exists(deleted))
    }

    @Test func aRootWithNoStoreTakesNoCopy() throws {
        let (support, root) = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(at: root.appending(path: "Profile-1"), withIntermediateDirectories: true)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "1") == .freshProfile)
        #expect(Self.copies(support).isEmpty)
        try FileManager.default.removeItem(at: root.appending(path: "Local State"))
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "2") == .freshProfile)
    }

    // MARK: Fixtures

    private static let stamp = Date.ISO8601FormatStyle(dateSeparator: .omitted, dateTimeSeparator: .standard,
                                                       timeSeparator: .omitted, includingFractionalSeconds: true, timeZone: .gmt)

    /// An Application Support folder with a Chromium root that has run (it has `Local State`).
    private static func support() throws -> (URL, URL) {
        let support = FileManager.default.temporaryDirectory.appending(path: "store-backup-\(UUID().uuidString)")
        let root = support.appending(path: "Chromium")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appending(path: "Local State").path, contents: Data("{}".utf8))
        return (support, root)
    }

    /// One launch: the copy step before `CefInitialize`, then Chromium's load, which deletes each cookie whose value
    /// does not start with the key tag prefix it reads.
    private static func launch(_ root: URL, version: String, reads prefix: String) throws {
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: version)
        for profile in try FileManager.default.contentsOfDirectory(atPath: root.path) where profile.hasPrefix("Profile-") {
            let sql = "DELETE FROM cookies WHERE substr(encrypted_value, 1, \(prefix.count)) != '\(prefix)'"
            try exec(root.appending(path: "\(profile)/Cookies"), sql)
        }
    }

    private static func copies(_ support: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: support.appending(path: "Chromium Backups").path)) ?? [])
            .filter { $0.first?.isNumber == true }.sorted()
    }

    private static func store(_ root: URL, _ profile: String, rows: [String: String]) throws -> URL {
        try FileManager.default.createDirectory(at: root.appending(path: profile), withIntermediateDirectories: true)
        let db = root.appending(path: "\(profile)/Cookies")
        try exec(db, "CREATE TABLE cookies (host_key TEXT, encrypted_value TEXT)")
        for (host, value) in rows { try exec(db, "INSERT INTO cookies VALUES ('\(host)', '\(value)')") }
        return db
    }

    private static func rows(_ db: URL) throws -> [String: String] {
        var handle: OpaquePointer?, statement: OpaquePointer?
        guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_finalize(statement); sqlite3_close(handle) }
        sqlite3_prepare_v2(handle, "SELECT host_key, encrypted_value FROM cookies", -1, &statement, nil)
        var result: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            result[String(cString: sqlite3_column_text(statement, 0))] = String(cString: sqlite3_column_text(statement, 1))
        }
        return result
    }

    private static func exec(_ db: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure() }
    }

    private struct Failure: Error {}
}
