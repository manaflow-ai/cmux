import CommonCrypto
import Foundation
import Security
import SQLite3
import Testing
@testable import CmuxNextBrowser

/// Lawrence's NIGHTLY lost its cookies at two updates in a row: the CEF 159 update of 2026-12-06 (#75865) wrote "v11"
/// and dropped every "v10" cookie, and the build after #76493 (2026-12-07) read "v10" again and dropped every "v11"
/// cookie. Chromium deletes a cookie it cannot decrypt when it loads a profile, and there was no copy from before the
/// launch. These tests run one profile through a row of app versions, with each launch's real keychain step
/// (``CEFKeyTagMigration/prepareKeychain(item:root:version:keychain:)``) and a stand-in for Chromium's load.
@Suite struct CEFStoreBackupTests {
    nonisolated private static let password = Data("cmux-test-safe-storage-password".utf8)
    private static let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")
    private static let v10 = CEFKeyTagMigration.deriveKey(password, salt: CEFSafeStorageKeyTag.currentSalt)
    private static let v11 = CEFKeyTagMigration.deriveKey(password, salt: CEFSafeStorageKeyTag.userDataDirSalt)

    // MARK: Updates across versions

    /// A profile a CEF 158 build wrote ("v10") and the CEF 159 build of 2026-12-06 wrote ("v11"), updated twice: every
    /// cookie is still there and readable after each update.
    @Test func cookiesSurviveEveryUpdate() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        try Self.set(cookies, host: "cef158.example", value: "a", tag: "v10", key: Self.v10)
        try Self.set(cookies, host: "cef159.example", value: "b", tag: "v11", key: Self.v11)

        // The first build with the switch: it reads and writes "v10".
        try Self.launch(root: root, version: "4796200082701")
        #expect(try Self.readable(cookies) == ["cef158.example": "a", "cef159.example": "b"])
        try Self.set(cookies, host: "after.example", value: "c", tag: "v10", key: Self.v10)

        // The next nightly.
        try Self.launch(root: root, version: "4796300000000")
        #expect(try Self.readable(cookies) == ["cef158.example": "a", "cef159.example": "b", "after.example": "c"])
        #expect(try Self.tags(cookies) == ["v10"])
    }

    /// A future build that reads another key again (the class of both losses): its load still deletes every cookie,
    /// but the copy its launch took first holds each one, byte for byte, readable with the key that wrote it.
    @Test func aKeyChangeAtAnUpdateLeavesACopyOfEveryCookie() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        try Self.set(cookies, host: "a.example", value: "a", tag: "v10", key: Self.v10)
        try Self.set(cookies, host: "b.example", value: "b", tag: "v11", key: Self.v11)
        try Self.launch(root: root, version: "1")
        let before = try Self.values(cookies)

        let unknown = CEFKeyTagMigration.deriveKey(Self.password, salt: Data("another-salt".utf8))
        try Self.launch(root: root, version: "2", reads: "v12", key: unknown)
        #expect(try Self.values(cookies).isEmpty)

        let copy = try #require(try Self.copies(support).last { $0.hasSuffix("-before-2") })
        let kept = support.appending(path: "Chromium Backups").appending(path: copy).appending(path: "Profile-1/Cookies")
        #expect(try Self.values(kept) == before)
        #expect(try Self.readable(kept) == ["a.example": "a", "b.example": "b"])
    }

    // MARK: When a copy is taken

    @Test func aLaunchOfTheSameVersionTakesNoCopy() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        let first = CEFStoreBackup.takeOnVersionChange(root: root, version: "7")
        #expect(try first == .copied(folder: Self.onlyCopy(support), files: 1))
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "7") == .sameVersion)
        #expect(try Self.copies(support).count == 1)
    }

    @Test func aFreshRootTakesNoCopy() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        try FileManager.default.removeItem(at: root.appending(path: "Local State"))
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "7") == .freshProfile)
        #expect(!FileManager.default.fileExists(atPath: support.appending(path: "Chromium Backups").path))
    }

    /// The key tag move copies the databases it changes first: the copy still holds the "v11" values.
    @Test func theKeyTagMoveCopiesWhatItChanges() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-2"))
        try Self.set(cookies, host: "b.example", value: "b", tag: "v11", key: Self.v11)
        let before = try Self.values(cookies)
        var given: [URL] = []
        let outcome = CEFKeyTagMigration.run(root: root, password: Self.password, beforeWrite: { databases in
            given = databases
            _ = CEFStoreBackup.take(root: root, label: CEFStoreBackup.keyTagLabel, databases: databases)
        })
        #expect(outcome == .migrated(rekeyed: 1))
        #expect(given.map { $0.resolvingSymlinksInPath().path } == [cookies.resolvingSymlinksInPath().path])
        let copy = try Self.onlyCopy(support)
        let kept = support.appending(path: "Chromium Backups").appending(path: copy).appending(path: "Profile-1/Cookies")
        #expect(try Self.values(kept) == before)
        #expect(try Self.tags(cookies) == ["v10"])
    }

    /// A loss noticed days and several nightlies later still has its copy: every copy younger than two weeks stays.
    /// Older ones go, except the newest 3 taken before an update; a folder this type did not name is never removed.
    @Test func copiesStayTwoWeeksAndTheNewestThreeStayLonger() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        let mine = support.appending(path: "Chromium Backups/kept by hand")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        let day: TimeInterval = 24 * 3600
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // One nightly a day for 6 days: all stay.
        for index in 0 ..< 6 {
            _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "n\(index)", now: start + Double(index) * day)
        }
        #expect(try Self.versions(support) == ["n0", "n1", "n2", "n3", "n4", "n5"])
        // A month later: only the newest 3 are left of the old ones.
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "n6", now: start + 40 * day)
        #expect(try Self.versions(support) == ["n4", "n5", "n6"])
        #expect(FileManager.default.fileExists(atPath: mine.path))
    }

    /// A "v11" value that never decrypts makes a key tag copy on every launch: those never push out a copy from
    /// before an update, and they go after two weeks.
    @Test func keyTagCopiesNeverPushOutTheCopyFromBeforeAnUpdate() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        try Self.set(cookies, host: "a.example", value: "a", tag: "v10", key: Self.v10)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "9", now: start)
        for index in 1 ... 25 {
            _ = CEFStoreBackup.take(root: root, label: CEFStoreBackup.keyTagLabel, databases: [cookies],
                                    now: start + Double(index) * 60)
        }
        var copies = try Self.copies(support)
        #expect(copies.filter { $0.hasSuffix("-before-9") }.count == 1)
        #expect(copies.filter { $0.hasSuffix("-" + CEFStoreBackup.keyTagLabel) }.count == CEFStoreBackup.keepAtMost)
        _ = CEFStoreBackup.take(root: root, label: CEFStoreBackup.keyTagLabel, databases: [cookies],
                                now: start + 30 * 24 * 3600)
        copies = try Self.copies(support)
        #expect(copies.filter { $0.hasSuffix("-before-9") }.count == 1)
        #expect(copies.filter { $0.hasSuffix("-" + CEFStoreBackup.keyTagLabel) }.count == 1)
    }

    /// Two copies in one second are two folders: neither copy fails.
    @Test func twoCopiesInOneSecondAreBothKept() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CEFStoreBackup.take(root: root, label: CEFStoreBackup.keyTagLabel, databases: [cookies], now: now)?.files == 1)
        #expect(CEFStoreBackup.take(root: root, label: CEFStoreBackup.keyTagLabel, databases: [cookies],
                                    now: now + 0.25)?.files == 1)
        #expect(try Self.copies(support).count == 2)
    }

    /// A copy that cannot finish leaves no folder, so failed launches never pile up or push out a good copy.
    @Test func aFailedCopyLeavesNoFolder() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // The same database twice: the second copy of one file fails ("file exists").
        #expect(CEFStoreBackup.take(root: root, label: "x", databases: [cookies, cookies], now: now) == nil)
        #expect(try Self.copies(support).isEmpty)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "1", now: now) == .copied(
            folder: CEFStoreBackup.timestamp(now) + "-before-1", files: 1))
    }

    /// The copies are 0700: another account on the Mac cannot list them.
    @Test func theCopiesAreThisUsersOnly() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "1")
        let parent = support.appending(path: "Chromium Backups")
        let copy = parent.appending(path: try Self.onlyCopy(support))
        for folder in [parent, copy, copy.appending(path: "Profile-1")] {
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
        }
    }

    /// Clear Browsing Data's cookies reach the copies: the profile's cookie copies go, its other stores and other
    /// profiles' copies stay.
    @Test func clearedCookiesGoFromTheCopies() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-2"))
        try Self.exec(root.appending(path: "Profile-1/Login Data"), "CREATE TABLE logins (password_value BLOB)")
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "1")
        let copy = support.appending(path: "Chromium Backups").appending(path: try Self.onlyCopy(support))
        CEFStoreBackup.forgetCookies(profileDirectory: "Profile-1", root: root)
        #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "Profile-1/Cookies").path))
        #expect(FileManager.default.fileExists(atPath: copy.appending(path: "Profile-1/Login Data").path))
        #expect(FileManager.default.fileExists(atPath: copy.appending(path: "Profile-2/Cookies").path))
    }

    /// A deleted profile's folders go from every copy, with its own store.
    @Test func aDeletedProfileGoesFromTheCopies() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let id = UUID().uuidString.lowercased()
        let directory = "Profile-" + id.uppercased()
        _ = try Self.cookieDatabase(in: root.appending(path: directory))
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-2"))
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "1")
        let copy = support.appending(path: "Chromium Backups").appending(path: try Self.onlyCopy(support))
        #expect(FileManager.default.fileExists(atPath: copy.appending(path: directory).path))
        #expect(BrowserProfileStorageCleanup(chromiumRoot: root).removeChromiumData(for: [id]) == [id])
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: directory).path))
        #expect(!FileManager.default.fileExists(atPath: copy.appending(path: directory).path))
        #expect(FileManager.default.fileExists(atPath: copy.appending(path: "Profile-2/Cookies").path))
    }

    /// A root with no store yet takes no copy and makes no folder.
    @Test func aRootWithNoStoreTakesNoCopy() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        try FileManager.default.createDirectory(at: root.appending(path: "Profile-1"), withIntermediateDirectories: true)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "1") == .freshProfile)
        #expect(try Self.copies(support).isEmpty)
        #expect(CEFStoreBackup.takeOnVersionChange(root: root, version: "1") == .sameVersion)
    }

    /// The copies are outside the Chromium root, so the key tag move never reads them as a profile.
    @Test func theCopiesAreNotAProfile() throws {
        let support = try Self.support()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Chromium")
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"))
        try Self.set(cookies, host: "b.example", value: "b", tag: "v11", key: Self.v11)
        _ = CEFStoreBackup.takeOnVersionChange(root: root, version: "1")
        #expect(CEFStoreBackup.folder(root: root).deletingLastPathComponent().path == support.path)
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 1))
    }

    // MARK: A launch

    /// The keychain item exists and this app may read it, as on every launch after the first.
    private struct OwnItem: CEFKeychainAccess {
        func defaultKeychainMissing() -> Bool { false }
        func exists(service: String, account: String) -> Bool { true }
        func readWithoutUI(service: String, account: String) -> Data? { CEFStoreBackupTests.password }
        func add(service: String, account: String, secret: Data) -> OSStatus { errSecDuplicateItem }
    }

    /// One app launch: the keychain step before `CefInitialize`, then Chromium's load, which deletes every cookie that
    /// does not decrypt with the key it reads (`reads`, `key`) or fails the host-key check.
    private static func launch(root: URL, version: String, reads tag: String = "v10", key: Data = v10) throws {
        _ = CEFKeyTagMigration.prepareKeychain(item: item, root: root, version: version, keychain: OwnItem())
        for profile in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let db = profile.appending(path: "Cookies")
            guard FileManager.default.fileExists(atPath: db.path) else { continue }
            for (host, value) in try values(db) where open(value, host: host, tag: tag, key: key) == nil {
                try exec(db, "DELETE FROM cookies WHERE host_key = '\(host)'")
            }
        }
    }

    // MARK: Fixtures

    /// An Application Support folder for one bundle, with a Chromium root that has run (it has `Local State`).
    private static func support() throws -> URL {
        let support = FileManager.default.temporaryDirectory.appending(path: "store-backup-\(UUID().uuidString)")
        let root = support.appending(path: "Chromium")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appending(path: "Local State").path, contents: Data("{}".utf8))
        return support
    }

    private static func copies(_ support: URL) throws -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: support.appending(path: "Chromium Backups").path)) ?? [])
            .filter { $0.first?.isNumber == true }
            .sorted()
    }

    /// The version of each copy taken before an update, oldest first.
    private static func versions(_ support: URL) throws -> [String] {
        try copies(support).compactMap { $0.components(separatedBy: "-before-").last }
    }

    private static func onlyCopy(_ support: URL) throws -> String {
        let copies = try copies(support)
        #expect(copies.count == 1)
        return try #require(copies.first)
    }

    private static func cookieDatabase(in profile: URL) throws -> URL {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let db = profile.appending(path: "Cookies")
        try exec(db, "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
        try exec(db, "INSERT INTO meta VALUES ('version', '24')")
        try exec(db, "CREATE TABLE cookies (host_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL, encrypted_value BLOB NOT NULL)")
        return db
    }

    /// A cookie as Chromium writes it since cookie DB version 24: SHA-256 of the host key, then the value.
    private static func set(_ db: URL, host: String, value: String, tag: String, key: Data) throws {
        let plain = sha256(Data(host.utf8)) + Data(value.utf8)
        let sealed = Data(tag.utf8) + CEFKeyTagMigration.crypt(CCOperation(kCCEncrypt), key: key, data: plain)!
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        let sql = "INSERT INTO cookies (host_key, name, value, encrypted_value) VALUES (?, 'sid', '', ?)"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, host, -1, transient)
        _ = sealed.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure() }
    }

    private static func open(_ sealed: Data, host: String, tag: String, key: Data) -> String? {
        guard sealed.starts(with: Data(tag.utf8)),
              let plain = CEFKeyTagMigration.crypt(CCOperation(kCCDecrypt), key: key, data: sealed.dropFirst(3)),
              plain.count >= 32, plain.prefix(32) == sha256(Data(host.utf8)) else { return nil }
        return String(data: plain.dropFirst(32), encoding: .utf8)
    }

    /// Each cookie that decrypts with the key its tag names, by host.
    private static func readable(_ db: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for (host, value) in try values(db) {
            let key = value.starts(with: Data("v11".utf8)) ? v11 : v10
            if let plain = open(value, host: host, tag: String(decoding: value.prefix(3), as: UTF8.self), key: key) {
                result[host] = plain
            }
        }
        return result
    }

    private static func tags(_ db: URL) throws -> Set<String> {
        Set(try values(db).values.map { String(decoding: $0.prefix(3), as: UTF8.self) })
    }

    private static func values(_ db: URL) throws -> [String: Data] {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT host_key, encrypted_value FROM cookies", -1, &statement, nil) == SQLITE_OK else {
            throw Failure()
        }
        defer { sqlite3_finalize(statement) }
        var result: [String: Data] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let host = String(cString: sqlite3_column_text(statement, 0))
            let length = Int(sqlite3_column_bytes(statement, 1))
            result[host] = length == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, 1), count: length)
        }
        return result
    }

    private static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
        return Data(digest)
    }

    private static func exec(_ db: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure() }
    }

    private struct Failure: Error {}
}
