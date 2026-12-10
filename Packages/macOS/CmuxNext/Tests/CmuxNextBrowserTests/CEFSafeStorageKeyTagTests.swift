import CommonCrypto
import Foundation
import Security
import SQLite3
import Testing
@testable import CmuxNextBrowser

/// CEF 159 cookie key-tag migration (`v11` -> `v10`):
/// PR #75865 rolled CEF 159 before `CrProductDirName` was added in PR #76493, so Chromium 159's
/// `KeychainKeyProviderUserDataDirProtection` encrypted cookies and Web Data with `"v11"` (`pepper`).
/// Once #76493 set `CrProductDirName`, Chromium switched back to `"v10"` (`saltysalt`) with no `"v11"`
/// decryptor, wiping every `"v11"` cookie on first load. `CEFKeyTagMigration` moves `"v11"` values back
/// to `"v10"` before `CefInitialize` while keeping `KeychainKeyProviderUserDataDirProtection` enabled.
@Suite struct CEFSafeStorageKeyTagTests {
    private static let password = Data("cmux-test-safe-storage-password".utf8)
    private static let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")

    // MARK: Protection stays enabled (CrProductDirName handles canonical launches)

    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.rc", "com.cmuxterm.app.debug.tag"])
    func chromiumKeepsUserDataDirProtectionEnabled(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 44, bundleIdentifier: bundle, environment: [:])
        #expect(!switches.arguments.contains { $0.contains("KeychainKeyProviderUserDataDirProtection") })
    }

    // MARK: Migrating v11 rows written by unpatched CEF 159 builds

    @Test func anUpdateKeepsOldV10CookiesAndMovesV11CookiesToV10() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let v10 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.currentSalt)
        let v11 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let other = CEFKeyTagMigration.deriveKey(Data("another-password".utf8), salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-1"), rows: [
            ("old.example", Self.seal("old-session", host: "old.example", key: v10, tag: "v10")),
            ("new.example", Self.seal("new-session", host: "new.example", key: v11, tag: "v11")),
            ("foreign.example", Self.seal("x", host: "foreign.example", key: other, tag: "v11")),
            ("plain.example", Data()),
        ])
        let before = try Self.values(cookies)

        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 1))

        let after = try Self.values(cookies)
        #expect(after["old.example"] == before["old.example"])
        #expect(try Self.open(after["old.example"], host: "old.example", key: v10) == "old-session")
        #expect(after["new.example"]?.prefix(3) == Data("v10".utf8))
        #expect(try Self.open(after["new.example"], host: "new.example", key: v10) == "new-session")
        // A value another key wrote is never touched.
        #expect(after["foreign.example"] == before["foreign.example"])
        #expect(after["plain.example"] == Data())
        // The foreign row is still "v11": the next launch checks again and still leaves it untouched.
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 0))
        #expect(try Self.values(cookies) == after)
    }

    @Test func theUsualLaunchReadsNoPassword() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let v10 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.currentSalt)
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-4"), rows: [
            ("old.example", Self.seal("old-session", host: "old.example", key: v10, tag: "v10")),
        ])
        var reads = 0
        #expect(CEFKeyTagMigration.run(root: root, password: { reads += 1; return Self.password }()) == .done)
        #expect(reads == 0)
    }

    /// A rollback or older CEF 159 build without CrProductDirName writes `"v11"` again; the next launch moves it too.
    @Test func valuesAnOlderBuildWritesLaterMoveToo() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let v11 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let v10 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.currentSalt)
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-5"), rows: [
            ("a.example", Self.seal("first", host: "a.example", key: v11, tag: "v11")),
        ])
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 1))
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .done)
        try Self.insert(cookies, "INSERT INTO cookies (host_key, name, value, encrypted_value) VALUES ('b.example', 'sid', '', ?)",
                        Self.seal("second", host: "b.example", key: v11, tag: "v11"))
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 1))
        #expect(try Self.open(Self.values(cookies)["b.example"], host: "b.example", key: v10) == "second")
    }

    @Test func savedPasswordsAndNotesMoveToo() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: "Profile-2")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let v11 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let v10 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.currentSalt)
        let sealedPassword = Data("v11".utf8) + CEFKeyTagMigration.encrypt(key: v11, data: Data("hunter2".utf8))!
        let sealedNote = Data("v11".utf8) + CEFKeyTagMigration.encrypt(key: v11, data: Data("recovery-code".utf8))!
        let db = profile.appending(path: "Login Data")
        try Self.exec(db, "CREATE TABLE logins (id INTEGER PRIMARY KEY, origin_url TEXT, password_value BLOB)")
        try Self.exec(db, "CREATE TABLE password_notes (id INTEGER PRIMARY KEY, value BLOB)")
        try Self.insert(db, "INSERT INTO logins (origin_url, password_value) VALUES ('https://a.example', ?)", sealedPassword)
        try Self.insert(db, "INSERT INTO password_notes (value) VALUES (?)", sealedNote)

        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 2))
        let movedPassword = try Self.blob(db, "SELECT password_value FROM logins")
        let movedNote = try Self.blob(db, "SELECT value FROM password_notes")
        #expect(movedPassword.prefix(3) == Data("v10".utf8))
        #expect(CEFKeyTagMigration.decrypt(key: v10, data: movedPassword.dropFirst(3)) == Data("hunter2".utf8))
        #expect(movedNote.prefix(3) == Data("v10".utf8))
        #expect(CEFKeyTagMigration.decrypt(key: v10, data: movedNote.dropFirst(3)) == Data("recovery-code".utf8))
    }

    @Test func webDataKeywordUrlHashMovesToV10AndLeavesForeignHashAlone() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: "Profile-7")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let v11 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let v10 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.currentSalt)
        let other = CEFKeyTagMigration.deriveKey(Data("foreign-password".utf8), salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let digest = Self.sha256(Data("https://duckduckgo.com/?q={searchTerms}".utf8))
        let sealedHash = Data("v11".utf8) + CEFKeyTagMigration.encrypt(key: v11, data: digest)!
        let foreignHash = Data("v11".utf8) + CEFKeyTagMigration.encrypt(key: other, data: digest)!
        let db = profile.appending(path: "Web Data")
        try Self.exec(db, "CREATE TABLE keywords (id INTEGER PRIMARY KEY, short_name TEXT, url_hash BLOB)")
        try Self.insert(db, "INSERT INTO keywords (short_name, url_hash) VALUES ('DuckDuckGo', ?)", sealedHash)
        try Self.insert(db, "INSERT INTO keywords (short_name, url_hash) VALUES ('Foreign', ?)", foreignHash)

        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 1))
        let moved = try Self.blob(db, "SELECT url_hash FROM keywords WHERE short_name = 'DuckDuckGo'")
        let untouched = try Self.blob(db, "SELECT url_hash FROM keywords WHERE short_name = 'Foreign'")
        #expect(moved.prefix(3) == Data("v10".utf8))
        #expect(CEFKeyTagMigration.decrypt(key: v10, data: moved.dropFirst(3)) == digest)
        #expect(untouched == foreignHash)
    }

    @Test func aPasswordThatDecryptsToNoiseStaysAsItIs() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: "Profile-6")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let v11 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let noise = Data("v11".utf8) + CEFKeyTagMigration.encrypt(key: v11, data: Data([0xFF, 0xFE, 0x80, 0x00]))!
        let db = profile.appending(path: "Login Data")
        try Self.exec(db, "CREATE TABLE logins (id INTEGER PRIMARY KEY, origin_url TEXT, password_value BLOB)")
        try Self.insert(db, "INSERT INTO logins (origin_url, password_value) VALUES ('https://a.example', ?)", noise)

        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 0))
        #expect(try Self.blob(db, "SELECT password_value FROM logins") == noise)
    }

    @Test func strictPaddingRejectsCorruptPaddingBytes() {
        let key = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let valid = CEFKeyTagMigration.encrypt(key: key, data: Data("abc".utf8))!
        #expect(CEFKeyTagMigration.decrypt(key: key, data: valid) == Data("abc".utf8))
        // Corrupt a byte in the ciphertext so decrypted padding bytes will not all match the pad length.
        var tampered = valid
        tampered[0] ^= 0xFF
        #expect(CEFKeyTagMigration.decrypt(key: key, data: tampered) == nil)
    }

    @Test func aFreshRootIsLeftAlone() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "keytag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .freshProfile)
    }

    @Test func aLockedDatabaseIsTriedAgainNextLaunch() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let v11 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let cookies = try Self.cookieDatabase(in: root.appending(path: "Profile-3"), rows: [
            ("new.example", Self.seal("new-session", host: "new.example", key: v11, tag: "v11")),
        ])
        var holder: OpaquePointer?
        #expect(sqlite3_open(cookies.path, &holder) == SQLITE_OK)
        #expect(sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .incomplete(rekeyed: 0))
        sqlite3_exec(holder, "ROLLBACK", nil, nil, nil)
        sqlite3_close(holder)
        #expect(CEFKeyTagMigration.run(root: root, password: Self.password) == .migrated(rekeyed: 1))
    }

    @Test func prepareKeychainMigratesWhenOwnItemExistsAndSkipsReadWhenNoV11() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let v11 = CEFKeyTagMigration.deriveKey(Self.password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        _ = try Self.cookieDatabase(in: root.appending(path: "Profile-8"), rows: [
            ("site.example", Self.seal("tok", host: "site.example", key: v11, tag: "v11")),
        ])
        let keychain = FakeKeychain(secret: Self.password)
        #expect(CEFKeyTagMigration.prepareKeychain(item: Self.item, root: root, keychain: keychain) == .ownItemExists)
        #expect(keychain.reads == 1)
        // Second launch finds no v11 rows and reads nothing from the keychain.
        #expect(CEFKeyTagMigration.prepareKeychain(item: Self.item, root: root, keychain: keychain) == .ownItemExists)
        #expect(keychain.reads == 1)
    }

    @Test func runtimeRunsKeyTagMigrationBeforeCefInitialize() throws {
        let runtimePath = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/CmuxNextBrowser/CEF/CEFRuntime.swift")
        let runtime = try String(contentsOf: runtimePath, encoding: .utf8)
        #expect(runtime.contains("CEFKeyTagMigration.prepareKeychain("))
        let awaitKeychain = try #require(runtime.range(of: "await keychain.value"))
        let finishStart = try #require(runtime.range(of: "try finishStart("))
        #expect(awaitKeychain.lowerBound < finishStart.lowerBound)
    }

    // MARK: Fixtures

    private final class FakeKeychain: CEFKeychainAccess, @unchecked Sendable {
        let secret: Data
        var reads = 0
        init(secret: Data) { self.secret = secret }
        func defaultKeychainMissing() -> Bool { false }
        func exists(service: String, account: String) -> Bool { true }
        func readWithoutUI(service: String, account: String) -> Data? {
            reads += 1
            return secret
        }
        func add(service: String, account: String, secret: Data) -> OSStatus { errSecSuccess }
    }

    private static func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "keytag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appending(path: "Local State").path, contents: Data("{}".utf8))
        return root
    }

    private static func seal(_ value: String, host: String, key: Data, tag: String) -> Data {
        let plain = sha256(Data(host.utf8)) + Data(value.utf8)
        return Data(tag.utf8) + CEFKeyTagMigration.encrypt(key: key, data: plain)!
    }

    private static func open(_ sealed: Data?, host: String, key: Data) throws -> String? {
        guard let sealed, sealed.starts(with: Data("v10".utf8)),
              let plain = CEFKeyTagMigration.decrypt(key: key, data: sealed.dropFirst(3)),
              plain.prefix(32) == sha256(Data(host.utf8)) else { return nil }
        return String(data: plain.dropFirst(32), encoding: .utf8)
    }

    private static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
        return Data(digest)
    }

    private static func cookieDatabase(in profile: URL, rows: [(String, Data)]) throws -> URL {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let db = profile.appending(path: "Cookies")
        try exec(db, "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
        try exec(db, "INSERT INTO meta VALUES ('version', '24')")
        try exec(db, "CREATE TABLE cookies (host_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL, encrypted_value BLOB NOT NULL)")
        for (host, value) in rows {
            try insert(db, "INSERT INTO cookies (host_key, name, value, encrypted_value) VALUES ('\(host)', 'sid', '', ?)", value)
        }
        return db
    }

    private static func values(_ db: URL) throws -> [String: Data] {
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(handle, "SELECT host_key, encrypted_value FROM cookies", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        var result: [String: Data] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let host = String(cString: sqlite3_column_text(statement, 0))
            let length = Int(sqlite3_column_bytes(statement, 1))
            result[host] = length == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, 1), count: length)
        }
        return result
    }

    private static func blob(_ db: URL, _ sql: String) throws -> Data {
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw Failure() }
        return Data(bytes: sqlite3_column_blob(statement, 0), count: Int(sqlite3_column_bytes(statement, 0)))
    }

    private static func exec(_ db: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure() }
    }

    private static func insert(_ db: URL, _ sql: String, _ value: Data) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if value.isEmpty {
            sqlite3_bind_zeroblob(statement, 1, 0)
        } else {
            _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), transient) }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure() }
    }

    private struct Failure: Error {}
}
