import CmuxNextCompat
import CommonCrypto
import Foundation
import os
import SQLite3

/// Before Chromium starts, re-encrypts every value written under another ``CEFSafeStorageKeyTag/known`` key to the key
/// this launch's Chromium will use (``CEFSafeStorageKeyTag/active(root:productDirName:applicationSupport:switches:)``),
/// so no key change between builds is a reason for Chromium to delete a cookie, password or card again. A value already
/// under the target key is never touched.
///
/// Each launch first checks, read-only, for any value under another known key (one `LIMIT 1` query per encrypted
/// column); the usual launch finds none and reads nothing from the keychain. There is no "done" marker, so values an
/// older or newer build writes later (a rollback, another copy) move on the next launch. Only cmux's own item's
/// password is used, read without a prompt. A value that does not decrypt with valid PKCS#7 padding under its tag's
/// key, or whose plaintext fails its column's check, is left untouched: it was not written with this password (such a
/// value keeps its source tag, so each launch while it is on disk reads the password and checks it again). Each
/// database moves in one transaction; one that cannot be read or written to completion is tried again next launch.
nonisolated enum CEFKeyTagMigration {
    enum Outcome: Equatable, Sendable {
        /// No value under another known key: nothing was read from the keychain.
        case done
        /// No Chromium profile yet.
        case freshProfile
        /// Every database with a value under another known key was read to completion; `rekeyed` values moved.
        case migrated(rekeyed: Int)
        /// A database or the root could not be read or written, or the password could not be read: next launch retries.
        case incomplete(rekeyed: Int)
    }

    /// Plaintext check applied before a decrypted value is written back under the target key, so data encrypted by
    /// another password is never rewritten as a value that decrypts cleanly.
    enum Plaintext: Equatable, Sendable {
        /// SHA-256 of the row's `host_key`, followed by the cookie value (cookie DB version 24+).
        case cookie
        /// UTF-8 text: passwords, notes, card numbers, IBANs, CVCs, tokens, autofill values.
        case text
        /// Fixed 32-byte digest (`Web Data` `keywords.url_hash`, `TemplateURLData::GenerateHash()`).
        case hash32
        /// A serialized message: only the full PKCS#7 padding check, so about 1 in 256 values another password wrote
        /// passes and is rewritten (it was undecryptable before and stays so, as different bytes).
        case bytes
    }

    /// Encrypted columns of each Chromium SQLite database in a profile (from Chromium 159 schemas), by path inside
    /// the profile folder. A missing file, table, or column is skipped.
    static let columns: [(file: String, table: String, column: String, plaintext: Plaintext)] = {
        var result: [(file: String, table: String, column: String, plaintext: Plaintext)] = []
        for file in ["Cookies", "Network/Cookies", "Extension Cookies", "Safe Browsing Cookies"] {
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
            ("keywords", "url_hash", .hash32),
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

    /// The re-encryption of one launch, handed to ``prepareKeychain``'s `around`: runs
    /// ``runIfNeeded(item:outcome:root:target:keychain:)`` and returns its outcome (nil: skipped).
    typealias Reencryption = () -> Outcome?

    /// The keychain step before `CefInitialize`: ``CEFKeychainMigration/prepare(item:profileRoot:keychain:fileManager:)``,
    /// then ``runIfNeeded(item:outcome:root:target:keychain:)`` toward the key `switches` and this app's
    /// `CrProductDirName` make Chromium use. `around` gets the item's outcome, the key Chromium will use (nil: not
    /// certain, nothing moves) and the re-encryption, and decides whether and when it runs (the profile root's owner
    /// runs it inside a migration, `CEFProfileLifecycle`); by default it runs at once.
    @discardableResult
    static func prepareKeychain(item: CEFKeychainItem, root: URL, switches: [String], keychain: any CEFKeychainAccess,
                                productDirName: String? = CEFSafeStorageKeyTag.appProductDirName,
                                applicationSupport: URL? = CEFSafeStorageKeyTag.userApplicationSupport,
                                around: (CEFKeychainMigration.Outcome, CEFSafeStorageKey?, Reencryption) -> Void = { _, _, rekey in _ = rekey() })
        -> CEFKeychainMigration.Outcome {
        let outcome = CEFKeychainMigration.prepare(item: item, profileRoot: root, keychain: keychain)
        let target = CEFSafeStorageKeyTag.active(root: root, productDirName: productDirName,
                                                 applicationSupport: applicationSupport, switches: switches)
        guard let target else {
            logger.fault("key tag: a symlink is on the profile root's path; Chromium's key is not certain, so nothing moves")
            around(outcome, nil, { nil })
            return outcome
        }
        if target != CEFSafeStorageKeyTag.v10 {
            // Every shipped channel's CrProductDirName names its root (scripts/verify-app-bundle-channel-metadata.sh).
            logger.fault("key tag: Chromium will use \(target.description, privacy: .public): CrProductDirName does not name the profile root")
        }
        around(outcome, target, { runIfNeeded(item: item, outcome: outcome, root: root, target: target, keychain: keychain) })
        return outcome
    }

    /// Runs ``run(root:target:password:)`` with cmux's own item's password when Chromium will use that item
    /// (`outcome` of ``CEFKeychainMigration``); returns nil when skipped.
    @discardableResult
    static func runIfNeeded(item: CEFKeychainItem, outcome: CEFKeychainMigration.Outcome, root: URL,
                            target: CEFSafeStorageKey, keychain: any CEFKeychainAccess) -> Outcome? {
        switch outcome {
        case .ownItemExists, .copiedSharedKey: break
        case .noKeychain, .freshProfile, .sharedKeyNotReadable, .addFailed: return nil
        }
        let result = run(root: root, target: target, password: keychain.readWithoutUI(service: item.service, account: item.account))
        if result != .done { logger.notice("key tag to \(target.description, privacy: .public): \(String(describing: result), privacy: .public)") }
        return result
    }

    /// Moves values under every other ``CEFSafeStorageKeyTag/known`` key in every profile under `root` to `target`.
    /// `password` is evaluated only when a database appears to hold such a value (or cannot be inspected read-only).
    static func run(root: URL, target: CEFSafeStorageKey, password readPassword: @autoclosure () -> Data?) -> Outcome {
        let sources = CEFSafeStorageKeyTag.known.filter { $0 != target }
        guard !sources.isEmpty else { return .done }
        let files = FileManager.checked
        guard files.fileExists(atPath: root.appending(path: "Local State").path) else { return .freshProfile }
        guard let profiles = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return .incomplete(rekeyed: 0)
        }
        var pending: [(database: URL, targets: [Target])] = []
        let databaseNames = Set(columns.map(\.file)).sorted()
        for profile in profiles where (try? profile.blockingResourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            for file in databaseNames {
                let database = profile.appending(path: file)
                guard files.fileExists(atPath: database.path) else { continue }
                let targets = columns.filter { $0.file == file }.map { (table: $0.table, column: $0.column, plaintext: $0.plaintext) }
                if mayHold(sources, database: database, targets: targets) { pending.append((database, targets)) }
            }
        }
        if pending.isEmpty { return .done }
        guard var password = readPassword(), !password.isEmpty else { return .incomplete(rekeyed: 0) }
        var keys = Rekey(from: Dictionary(uniqueKeysWithValues: sources.map { ($0.tag, deriveKey(password, salt: $0.salt)) }),
                         toTag: target.tag, to: deriveKey(password, salt: target.salt))
        password.resetBytes(in: 0 ..< password.count)
        defer { keys.wipe() }
        guard !keys.to.isEmpty, !keys.from.values.contains(where: \.isEmpty) else { return .incomplete(rekeyed: 0) }
        var rekeyed = 0
        var failed = false
        for (database, targets) in pending {
            if let count = rekey(database: database, targets: targets, keys: keys) {
                rekeyed += count
            } else {
                failed = true
                let name = "\(database.deletingLastPathComponent().lastPathComponent)/\(database.lastPathComponent)"
                logger.error("key tag: \(name, privacy: .public) not migrated")
            }
        }
        return failed ? .incomplete(rekeyed: rekeyed) : .migrated(rekeyed: rekeyed)
    }

    /// The derived keys of one run: each source tag's key, and the target's tag and key. The run holds the only copy
    /// and zeroes it in place when it ends (``wipe()``).
    struct Rekey {
        var from: [Data: Data]
        let toTag: Data
        var to: Data

        mutating func wipe() {
            for tag in Array(from.keys) {
                if var key = from.removeValue(forKey: tag) { key.resetBytes(in: 0 ..< key.count) }
            }
            to.resetBytes(in: 0 ..< to.count)
        }
    }

    /// The SQL condition "the column's first 3 bytes are one of `tags`"; tags come only from ``CEFSafeStorageKeyTag/known``.
    private static func prefixCondition(_ column: String, tags: [Data]) -> String {
        let literals = tags.map { "X'" + $0.map { String(format: "%02X", $0) }.joined() + "'" }
        return "substr(\"\(column)\", 1, 3) IN (\(literals.joined(separator: ", ")))"
    }

    /// Whether a read-only check finds a value under one of `sources` in `targets` or cannot tell (locked, hot journal,
    /// unreadable): `true` triggers the read-write pass.
    static func mayHold(_ sources: [CEFSafeStorageKey], database: URL, targets: [Target]) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            return true
        }
        defer { sqlite3_close(db) }
        let tags = sources.map(\.tag)
        for target in targets {
            // A schema that cannot be read (a lock, a hot journal) is "cannot tell", never "no such column".
            guard let exists = hasColumn(db, table: target.table, column: target.column) else { return true }
            guard exists else { continue }
            var query: OpaquePointer?
            let sql = "SELECT 1 FROM \"\(target.table)\" WHERE \(prefixCondition(target.column, tags: tags)) LIMIT 1"
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { sqlite3_finalize(query); return true }
            let step = sqlite3_step(query)
            sqlite3_finalize(query)
            if step != SQLITE_DONE { return true }
        }
        return false
    }

    /// Rekeys `targets` of one database in a single transaction: returns the count of rows moved, or nil on failure.
    static func rekey(database: URL, targets: [Target], keys: Rekey) -> Int? {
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
            guard exists == true, let moved = rekey(db, target: target, keys: keys) else {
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

    /// Reads every row of one column under a source key (nil if scanning stops on an error), then updates each valid row.
    private static func rekey(_ db: OpaquePointer, target: Target, keys: Rekey) -> Int? {
        // Table and column names come exclusively from ``columns``.
        let (table, column) = (target.table, target.column)
        let host = target.plaintext == .cookie ? "host_key" : "NULL"
        let condition = prefixCondition(column, tags: Array(keys.from.keys))
        let select = "SELECT rowid, \"\(column)\", \(host) FROM \"\(table)\" WHERE \(condition)"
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
            guard let rekeyed = rekeyValue(value, keys: keys, plaintext: target.plaintext, hostKey: hostKey) else { continue }
            sqlite3_reset(update)
            _ = rekeyed.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32($0.count), sqliteTransient) }
            sqlite3_bind_int64(update, 2, rowid)
            guard sqlite3_step(update) == SQLITE_DONE else { return nil }
            moved += 1
        }
        return moved
    }

    /// Re-encrypts one value under a source key with the target key, or returns nil when its tag is not a source, it
    /// does not decrypt with valid full PKCS#7 padding under that source's key, or its plaintext fails `plaintext`'s check.
    static func rekeyValue(_ value: Data, keys: Rekey, plaintext: Plaintext, hostKey: String? = nil) -> Data? {
        guard value.count > 3, let from = keys.from[Data(value.prefix(3))],
              var plain = decrypt(key: from, data: value.dropFirst(3)) else { return nil }
        defer { plain.resetBytes(in: 0 ..< plain.count) }
        switch plaintext {
        case .cookie:
            guard let hostKey, plain.count >= 32, plain.prefix(32) == sha256(Data(hostKey.utf8)) else { return nil }
        case .text:
            guard isUTF8(plain) else { return nil }
        case .hash32:
            guard plain.count == 32 else { return nil }
        case .bytes:
            break
        }
        guard let sealed = encrypt(key: keys.to, data: plain) else { return nil }
        return keys.toTag + sealed
    }

    /// Chromium's macOS key derivation: PBKDF2-HMAC-SHA1 of the keychain password, 1003 iterations, 16 bytes.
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

    /// AES-128-CBC with Chromium's fixed IV of 16 spaces and PKCS#7 padding.
    static func encrypt(key: Data, data: Data) -> Data? {
        cryptRaw(CCOperation(kCCEncrypt), options: CCOptions(kCCOptionPKCS7Padding), key: key, data: data)
    }

    /// AES-128-CBC decryption with Chromium's fixed IV of 16 spaces and strict full PKCS#7 padding
    /// validation (every trailing padding byte must match the padding length, matching BoringSSL).
    static func decrypt(key: Data, data: Data) -> Data? {
        guard !data.isEmpty, data.count % kCCBlockSizeAES128 == 0,
              var raw = cryptRaw(CCOperation(kCCDecrypt), options: 0, key: key, data: data),
              let last = raw.last else { return nil }
        defer { raw.resetBytes(in: 0 ..< raw.count) }
        let pad = Int(last)
        guard pad >= 1, pad <= kCCBlockSizeAES128, pad <= raw.count else { return nil }
        var diff: UInt8 = 0
        for byte in raw.suffix(pad) { diff |= byte ^ last }
        guard diff == 0 else { return nil }
        return Data(raw.dropLast(pad))
    }

    private static func cryptRaw(_ operation: CCOperation, options: CCOptions, key: Data, data: Data) -> Data? {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = output.count
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), options,
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, data.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        return status == kCCSuccess ? output.prefix(written) : nil
    }

    /// Whether `data` is valid UTF-8, read in place without copying the plaintext.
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
