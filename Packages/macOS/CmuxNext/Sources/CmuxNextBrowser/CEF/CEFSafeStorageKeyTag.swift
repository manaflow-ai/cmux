import CmuxNextCompat
import CommonCrypto
import Foundation
import os
import SQLite3

/// Which key Chromium encrypts cookies and saved passwords with: always the "v10" key of cmux's own Safe Storage item.
///
/// Chromium 159 (`browser_process_impl.cc`, `kKeychainKeyProviderUserDataDirProtection`, on by default) gives a
/// browser with a non-default user data dir a second key, "v11" (the same keychain password, PBKDF2 salt "pepper"),
/// and reports the "v10" key, the one every earlier build wrote, as temporarily unavailable. cmux always runs with
/// its own root cache, so the first CEF 159 launch could not read one existing cookie: Chromium dropped each one's
/// eTLD+1 group, and the fork's keep-undecryptable patch did not keep them, because a key counts as unavailable there
/// only while nothing encrypts, and "v11" did (Lawrence's NIGHTLY, 2026-12-06, after #75865: the default profile kept
/// only the 84 cookies set again since, every one "v11", with 155 of its 168 pages free; each profile not opened since
/// still had only "v10" rows).
///
/// The feature guards Chrome's one shared "Chrome Safe Storage" item: a Chrome started on another data dir must not
/// read the default profile's data. cmux's item is already its own, one account per bundle (``CEFKeychainItem``), so
/// the feature only changes cmux's key. The browser process starts with it off, so Chromium reads and writes "v10" as
/// before, and ``CEFKeyTagMigration`` turns back the rows a CEF 159 build wrote with "v11" before Chromium starts.
nonisolated enum CEFSafeStorageKeyTag {
    /// The switch that keeps the "v10" key the one Chromium reads and writes.
    static let userDataDirProtectionOff = "disable-features=KeychainKeyProviderUserDataDirProtection"
    /// The prefix of the key Chromium reads and writes on macOS.
    static let current = Data("v10".utf8)
    /// The prefix CEF 159 wrote while the feature was on.
    static let userDataDir = Data("v11".utf8)
    /// PBKDF2 salts of the two keys (`keychain_key_provider.mm`, `browser_process_impl.cc`).
    static let currentSalt = Data("saltysalt".utf8)
    static let userDataDirSalt = Data("pepper".utf8)
}

/// Re-encrypts, once per root cache, every value a CEF 159 build wrote with the "v11" key to the "v10" key, before
/// Chromium starts (``CEFSafeStorageKeyTag``). Without it, the cookies and passwords saved while that build ran would
/// be dropped by the next launch, which reads only "v10".
///
/// Only cmux's own item's password is used, read without a prompt. A value that does not decrypt with the "v11" key
/// stays as it is. Each database is changed in one transaction; when one cannot be opened or written, the root is
/// tried again next launch.
nonisolated enum CEFKeyTagMigration {
    enum Outcome: Equatable, Sendable {
        /// An earlier launch finished it (the marker file exists).
        case done
        /// No Chromium profile yet.
        case freshProfile
        /// Every database was read; `rekeyed` values moved from "v11" to "v10".
        case migrated(rekeyed: Int)
        /// A database failed; nothing marked, so the next launch tries again.
        case incomplete(rekeyed: Int)
    }

    /// The file whose presence says the root has no "v11" value left.
    static let markerName = "cmux-safe-storage-v10"

    /// The encrypted columns of each Chromium database (file name, table, column). A missing table or column is skipped.
    static let columns: [(file: String, table: String, column: String)] = [
        ("Cookies", "cookies", "encrypted_value"),
        ("Extension Cookies", "cookies", "encrypted_value"),
        ("Login Data", "logins", "password_value"),
        ("Login Data", "password_notes", "value"),
        ("Login Data For Account", "logins", "password_value"),
        ("Login Data For Account", "password_notes", "value"),
        ("Web Data", "credit_cards", "card_number_encrypted"),
        ("Web Data", "local_ibans", "value_encrypted"),
        ("Web Data", "local_stored_cvc", "value_encrypted"),
        ("Web Data", "token_service", "encrypted_token"),
        ("Account Web Data", "credit_cards", "card_number_encrypted"),
        ("Account Web Data", "local_ibans", "value_encrypted"),
        ("Account Web Data", "local_stored_cvc", "value_encrypted"),
        ("Account Web Data", "token_service", "encrypted_token"),
    ]

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.key-tag")

    /// The keychain step before `CefInitialize`: ``CEFKeychainMigration/prepare(item:profileRoot:keychain:fileManager:)``,
    /// then ``runIfNeeded(item:outcome:root:keychain:)``.
    static func prepareKeychain(item: CEFKeychainItem, root: URL, keychain: any CEFKeychainAccess) -> CEFKeychainMigration.Outcome {
        let outcome = CEFKeychainMigration.prepare(item: item, profileRoot: root, keychain: keychain)
        runIfNeeded(item: item, outcome: outcome, root: root, keychain: keychain)
        return outcome
    }

    /// Runs ``run(root:password:)`` with cmux's own item's password when Chromium will use that item
    /// (`outcome` of ``CEFKeychainMigration``); nil when it did not run.
    @discardableResult
    static func runIfNeeded(item: CEFKeychainItem, outcome: CEFKeychainMigration.Outcome, root: URL,
                            keychain: any CEFKeychainAccess) -> Outcome? {
        switch outcome {
        case .ownItemExists, .copiedSharedKey: break
        case .noKeychain, .freshProfile, .sharedKeyNotReadable, .addFailed: return nil
        }
        if FileManager.checked.fileExists(atPath: root.appending(path: markerName).path) { return .done }
        guard var password = keychain.readWithoutUI(service: item.service, account: item.account), !password.isEmpty else {
            return nil
        }
        defer { password.resetBytes(in: 0 ..< password.count) }
        let result = run(root: root, password: password)
        logger.notice("key tag: \(String(describing: result), privacy: .public)")
        return result
    }

    static func run(root: URL, password: Data) -> Outcome {
        let files = FileManager.checked
        let marker = root.appending(path: markerName)
        if files.fileExists(atPath: marker.path) { return .done }
        guard files.fileExists(atPath: root.appending(path: "Local State").path) else { return .freshProfile }
        let from = deriveKey(password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let to = deriveKey(password, salt: CEFSafeStorageKeyTag.currentSalt)
        guard !from.isEmpty, !to.isEmpty else { return .incomplete(rekeyed: 0) }
        let profiles = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var rekeyed = 0
        var failed = false
        for profile in profiles where (try? profile.blockingResourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            for file in Set(columns.map(\.file)) {
                let database = profile.appending(path: file)
                guard files.fileExists(atPath: database.path) else { continue }
                let targets = columns.filter { $0.file == file }.map { ($0.table, $0.column) }
                if let count = rekey(database: database, targets: targets, from: from, to: to) {
                    rekeyed += count
                } else {
                    failed = true
                    logger.error("key tag: \(profile.lastPathComponent, privacy: .public)/\(file, privacy: .public) not migrated")
                }
            }
        }
        if failed { return .incomplete(rekeyed: rekeyed) }
        _ = files.createFile(atPath: marker.path, contents: Data())
        return .migrated(rekeyed: rekeyed)
    }

    /// Rekeys `targets` of one database in one transaction: the number of values moved, or nil when it failed.
    static func rekey(database: URL, targets: [(table: String, column: String)], from: Data, to: Data) -> Int? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return nil }
        var count = 0
        for target in targets where hasColumn(db, table: target.table, column: target.column) {
            guard let moved = rekey(db, table: target.table, column: target.column, from: from, to: to) else {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                return nil
            }
            count += moved
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return nil
        }
        return count
    }

    private static func hasColumn(_ db: OpaquePointer, table: String, column: String) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM pragma_table_info(?) WHERE name = ?", -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, table, -1, sqliteTransient)
        sqlite3_bind_text(statement, 2, column, -1, sqliteTransient)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func rekey(_ db: OpaquePointer, table: String, column: String, from: Data, to: Data) -> Int? {
        // Names come from ``columns`` only, never from the database. A cookie row's host key checks its plaintext.
        let host = table == "cookies" ? "host_key" : "NULL"
        let select = "SELECT rowid, \"\(column)\", \(host) FROM \"\(table)\" WHERE substr(\"\(column)\", 1, 3) = CAST('v11' AS BLOB)"
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, select, -1, &query, nil) == SQLITE_OK else { sqlite3_finalize(query); return nil }
        var rows: [(Int64, Data, String?)] = []
        while sqlite3_step(query) == SQLITE_ROW {
            let length = Int(sqlite3_column_bytes(query, 1))
            guard length > 0, let bytes = sqlite3_column_blob(query, 1) else { continue }
            let hostKey = sqlite3_column_text(query, 2).map { String(cString: $0) }
            rows.append((sqlite3_column_int64(query, 0), Data(bytes: bytes, count: length), hostKey))
        }
        sqlite3_finalize(query)
        var update: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE \"\(table)\" SET \"\(column)\" = ? WHERE rowid = ?", -1, &update, nil) == SQLITE_OK else {
            sqlite3_finalize(update)
            return nil
        }
        defer { sqlite3_finalize(update) }
        var moved = 0
        for (rowid, value, hostKey) in rows {
            guard let rekeyed = rekeyValue(value, from: from, to: to, hostKey: hostKey) else { continue }
            sqlite3_reset(update)
            _ = rekeyed.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32($0.count), sqliteTransient) }
            sqlite3_bind_int64(update, 2, rowid)
            guard sqlite3_step(update) == SQLITE_DONE else { return nil }
            moved += 1
        }
        return moved
    }

    /// One "v11" value as the same plaintext under the "v10" key, or nil when it does not decrypt with `from`.
    ///
    /// CommonCrypto checks only the last padding byte, so a value another key wrote often "decrypts" to noise.
    /// A cookie (`hostKey` set) must start with SHA-256 of its host key, as Chromium checks on load (cookie DB
    /// version 24 and up, which every build that wrote "v11" uses), so noise is never written back as a cookie.
    static func rekeyValue(_ value: Data, from: Data, to: Data, hostKey: String? = nil) -> Data? {
        guard value.starts(with: CEFSafeStorageKeyTag.userDataDir),
              var plain = crypt(CCOperation(kCCDecrypt), key: from, data: value.dropFirst(3)) else { return nil }
        defer { plain.resetBytes(in: 0 ..< plain.count) }
        if let hostKey, plain.count < 32 || plain.prefix(32) != sha256(Data(hostKey.utf8)) { return nil }
        guard let sealed = crypt(CCOperation(kCCEncrypt), key: to, data: plain) else { return nil }
        return CEFSafeStorageKeyTag.current + sealed
    }

    /// Chromium's macOS key: PBKDF2-HMAC-SHA1 of the keychain password, 1003 iterations, 16 bytes.
    static func deriveKey(_ password: Data, salt: Data) -> Data {
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let status = password.withUnsafeBytes { raw in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), raw.baseAddress?.assumingMemoryBound(to: Int8.self), password.count,
                                     saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
            }
        }
        return status == kCCSuccess ? Data(key) : Data()
    }

    /// AES-128-CBC with Chromium's fixed IV of 16 spaces and PKCS#7 padding; nil on a padding or key error.
    static func crypt(_ operation: CCOperation, key: Data, data: Data) -> Data? {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = output.count
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, data.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        return status == kCCSuccess ? output.prefix(written) : nil
    }

    private static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
        return Data(digest)
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
