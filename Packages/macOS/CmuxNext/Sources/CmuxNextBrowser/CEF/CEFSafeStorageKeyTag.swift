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

/// Re-encrypts every value a CEF 159 build wrote with the "v11" key to the "v10" key, before Chromium starts
/// (``CEFSafeStorageKeyTag``). Without it, the cookies and passwords saved while that build ran would be dropped by the
/// next launch, which reads only "v10".
///
/// Each launch first looks, read-only, for a "v11" value (one `LIMIT 1` query per encrypted column); the usual launch
/// finds none and reads nothing from the keychain. There is no "done" marker: a CEF 159 build without the switch that
/// runs on the same root later (a rollback, an older dev build) writes "v11" again, and the next launch moves it.
/// Only cmux's own item's password is used, read without a prompt. The databases it changes are copied first
/// (``CEFStoreBackup``), and every store is copied on the first launch of each new version, before this runs. A value that does not decrypt with the "v11" key,
/// or whose plaintext fails its column's check, stays as it is. Each database is changed in one transaction; one that
/// cannot be read or written to the end is tried again next launch.
nonisolated enum CEFKeyTagMigration {
    enum Outcome: Equatable, Sendable {
        /// No "v11" value found: nothing was read from the keychain.
        case done
        /// No Chromium profile yet.
        case freshProfile
        /// Every database with a "v11" value was read to the end; `rekeyed` values moved from "v11" to "v10".
        case migrated(rekeyed: Int)
        /// A database or the root could not be read or written, or the password could not be read: the next launch
        /// tries again.
        case incomplete(rekeyed: Int)
    }

    /// What a decrypted value must look like before it is written back, so that noise that a CommonCrypto padding
    /// check let through (a value another key wrote) is never stored as a value that decrypts.
    enum Plaintext: Sendable {
        /// SHA-256 of the row's `host_key`, then the value (cookie DB version 24 and up, which every build that wrote
        /// "v11" uses; Chromium checks the same on load).
        case cookie
        /// UTF-8 text: passwords, notes, card numbers, IBANs, CVCs, tokens, autofill values.
        case text
        /// A serialized message with no check of its own.
        case bytes
    }

    /// The encrypted columns of each Chromium database in a profile (file, table, column, plaintext), from the schema
    /// of Lawrence's NIGHTLY profile on CEF 159. A missing file, table or column is skipped.
    static let columns: [(file: String, table: String, column: String, plaintext: Plaintext)] = {
        var result: [(file: String, table: String, column: String, plaintext: Plaintext)] = []
        for file in ["Cookies", "Extension Cookies", "Safe Browsing Cookies"] {
            result.append((file, "cookies", "encrypted_value", .cookie))
        }
        for file in ["Login Data", "Login Data For Account"] {
            result.append((file, "logins", "password_value", .text))
            result.append((file, "password_notes", "value", .text))
        }
        let webData: [(table: String, column: String, plaintext: Plaintext)] = [
            ("credit_cards", "card_number_encrypted", .text),
            ("local_ibans", "value_encrypted", .text),
            ("local_stored_cvc", "value_encrypted", .text),
            ("server_stored_cvc", "value_encrypted", .text),
            ("token_service", "encrypted_token", .text),
            ("autofill_ai_attributes", "value_encrypted", .text),
            ("generic_payment_instruments", "serialized_value_encrypted", .bytes),
            ("payment_instrument_creation_options", "serialized_value_encrypted", .bytes),
        ]
        for file in ["Web Data", "Account Web Data"] {
            result += webData.map { (file, $0.table, $0.column, $0.plaintext) }
        }
        return result
    }()

    typealias Target = (table: String, column: String, plaintext: Plaintext)

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.key-tag")

    /// The keychain step before `CefInitialize`: a copy of every store on a new version (``CEFStoreBackup``), then
    /// ``CEFKeychainMigration/prepare(item:profileRoot:keychain:fileManager:)``, then
    /// ``runIfNeeded(item:outcome:root:keychain:)``.
    static func prepareKeychain(item: CEFKeychainItem, root: URL, version: String = CEFStoreBackup.appVersion,
                                keychain: any CEFKeychainAccess) -> CEFKeychainMigration.Outcome {
        let backup = CEFStoreBackup.takeOnVersionChange(root: root, version: version)
        if backup == .failed { logger.error("key tag: no store backup for \(version, privacy: .public)") }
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
        let result = run(root: root, password: keychain.readWithoutUI(service: item.service, account: item.account),
                         beforeWrite: { _ = CEFStoreBackup.take(root: root, label: CEFStoreBackup.keyTagLabel, databases: $0) })
        if result != .done { logger.notice("key tag: \(String(describing: result), privacy: .public)") }
        return result
    }

    /// Moves the "v11" values of every profile in `root`. `password` is read only when a "v11" value was found;
    /// `beforeWrite` gets the databases about to change first (a copy of them: ``CEFStoreBackup``). A failed copy does
    /// not stop the move: without it, Chromium deletes those values at launch.
    static func run(root: URL, password readPassword: @autoclosure () -> Data?,
                    beforeWrite: ([URL]) -> Void = { _ in }) -> Outcome {
        let files = FileManager.checked
        guard files.fileExists(atPath: root.appending(path: "Local State").path) else { return .freshProfile }
        guard let profiles = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return .incomplete(rekeyed: 0)
        }
        var pending: [(database: URL, targets: [Target])] = []
        for profile in profiles where (try? profile.blockingResourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            for file in Set(columns.map(\.file)).sorted() {
                let database = profile.appending(path: file)
                guard files.fileExists(atPath: database.path) else { continue }
                let targets = columns.filter { $0.file == file }.map { (table: $0.table, column: $0.column, plaintext: $0.plaintext) }
                if mayHoldV11(database: database, targets: targets) { pending.append((database, targets)) }
            }
        }
        if pending.isEmpty { return .done }
        guard var password = readPassword(), !password.isEmpty else { return .incomplete(rekeyed: 0) }
        let from = deriveKey(password, salt: CEFSafeStorageKeyTag.userDataDirSalt)
        let to = deriveKey(password, salt: CEFSafeStorageKeyTag.currentSalt)
        password.resetBytes(in: 0 ..< password.count)
        guard !from.isEmpty, !to.isEmpty else { return .incomplete(rekeyed: 0) }
        beforeWrite(pending.map(\.database))
        var rekeyed = 0
        var failed = false
        for (database, targets) in pending {
            if let count = rekey(database: database, targets: targets, from: from, to: to) {
                rekeyed += count
            } else {
                failed = true
                let name = "\(database.deletingLastPathComponent().lastPathComponent)/\(database.lastPathComponent)"
                logger.error("key tag: \(name, privacy: .public) not migrated")
            }
        }
        return failed ? .incomplete(rekeyed: rekeyed) : .migrated(rekeyed: rekeyed)
    }

    /// Whether a read-only look finds a "v11" value in `targets`, or cannot tell (locked, unreadable): true means rekey.
    static func mayHoldV11(database: URL, targets: [Target]) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            return true
        }
        defer { sqlite3_close(db) }
        for target in targets {
            // A schema that cannot be read (a lock, a hot journal) is "cannot tell", never "no such column".
            guard let exists = hasColumn(db, table: target.table, column: target.column) else { return true }
            guard exists else { continue }
            var query: OpaquePointer?
            let sql = "SELECT 1 FROM \"\(target.table)\" WHERE substr(\"\(target.column)\", 1, 3) = CAST('v11' AS BLOB) LIMIT 1"
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { sqlite3_finalize(query); return true }
            let step = sqlite3_step(query)
            sqlite3_finalize(query)
            if step != SQLITE_DONE { return true }
        }
        return false
    }

    /// Rekeys `targets` of one database in one transaction: the number of values moved, or nil when it failed.
    static func rekey(database: URL, targets: [Target], from: Data, to: Data) -> Int? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return nil }
        var count = 0
        for target in targets {
            let exists = hasColumn(db, table: target.table, column: target.column)
            if exists == false { continue }
            guard exists == true, let moved = rekey(db, target: target, from: from, to: to) else {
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

    /// Whether `table` has `column`; nil when the schema could not be read.
    private static func hasColumn(_ db: OpaquePointer, table: String, column: String) -> Bool? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM pragma_table_info(?) WHERE name = ?", -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            return nil
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, table, -1, sqliteTransient)
        sqlite3_bind_text(statement, 2, column, -1, sqliteTransient)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: return nil
        }
    }

    /// The rows of one column, read to the end (nil when the scan stops on an error), then each one moved.
    private static func rekey(_ db: OpaquePointer, target: Target, from: Data, to: Data) -> Int? {
        // Names come from ``columns`` only, never from the database. A cookie row's host key checks its plaintext.
        let (table, column) = (target.table, target.column)
        let host = target.plaintext == .cookie ? "host_key" : "NULL"
        let select = "SELECT rowid, \"\(column)\", \(host) FROM \"\(table)\" WHERE substr(\"\(column)\", 1, 3) = CAST('v11' AS BLOB)"
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, select, -1, &query, nil) == SQLITE_OK else { sqlite3_finalize(query); return nil }
        var rows: [(Int64, Data, String?)] = []
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let length = Int(sqlite3_column_bytes(query, 1))
            if length > 0, let bytes = sqlite3_column_blob(query, 1) {
                let hostKey = sqlite3_column_text(query, 2).map { String(cString: $0) }
                rows.append((sqlite3_column_int64(query, 0), Data(bytes: bytes, count: length), hostKey))
            }
            step = sqlite3_step(query)
        }
        sqlite3_finalize(query)
        guard step == SQLITE_DONE else { return nil }
        var update: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE \"\(table)\" SET \"\(column)\" = ? WHERE rowid = ?", -1, &update, nil) == SQLITE_OK else {
            sqlite3_finalize(update)
            return nil
        }
        defer { sqlite3_finalize(update) }
        var moved = 0
        for (rowid, value, hostKey) in rows {
            guard let rekeyed = rekeyValue(value, from: from, to: to, plaintext: target.plaintext, hostKey: hostKey) else { continue }
            sqlite3_reset(update)
            _ = rekeyed.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32($0.count), sqliteTransient) }
            sqlite3_bind_int64(update, 2, rowid)
            guard sqlite3_step(update) == SQLITE_DONE else { return nil }
            moved += 1
        }
        return moved
    }

    /// One "v11" value as the same plaintext under the "v10" key, or nil when it does not decrypt with `from` or its
    /// plaintext fails `plaintext`'s check. CommonCrypto checks only the padding, so a value another key wrote can
    /// "decrypt" to noise; the check keeps that noise from being written back as a value that decrypts.
    static func rekeyValue(_ value: Data, from: Data, to: Data, plaintext: Plaintext, hostKey: String? = nil) -> Data? {
        guard value.starts(with: CEFSafeStorageKeyTag.userDataDir),
              var plain = crypt(CCOperation(kCCDecrypt), key: from, data: value.dropFirst(3)) else { return nil }
        defer { plain.resetBytes(in: 0 ..< plain.count) }
        switch plaintext {
        case .cookie:
            guard let hostKey, plain.count >= 32, plain.prefix(32) == sha256(Data(hostKey.utf8)) else { return nil }
        case .text:
            guard isUTF8(plain) else { return nil }
        case .bytes:
            break
        }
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

    /// Whether `data` is valid UTF-8, read in place (no copy of the plaintext).
    private static func isUTF8(_ data: Data) -> Bool {
        !transcode(data.makeIterator(), from: UTF8.self, to: UTF32.self, stoppingOnError: true, into: { _ in })
    }

    private static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
        return Data(digest)
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
