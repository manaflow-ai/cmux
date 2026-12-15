import CommonCrypto
import Foundation
import Security
import SQLite3
import Testing
@testable import CmuxNextBrowser

/// A Chromium key change between builds must never cost a stored cookie, password or card (`CEFKeyTagMigration`).
///
/// #75865 (CEF 159) made Chromium encrypt with `"v11"` and drop every `"v10"` cookie; #76493 (`CrProductDirName`)
/// made it encrypt with `"v10"` again and drop every `"v11"` cookie of the 159 window. Chromium drops a value it
/// cannot decrypt whenever its own key is available, so these tests check, on real SQLite files with Chromium's
/// crypto, that after the pre-start step no value written with cmux's password is one Chromium would drop, whichever
/// known key the previous build wrote and whichever key this build uses.
@Suite struct CEFSafeStorageKeyTagTests {
    private static let password = Data("cmux-test-safe-storage-password".utf8)
    private static let foreignPassword = Data("another-password".utf8)
    private static let item = CEFKeychainItem.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly")
    private static let v10 = CEFSafeStorageKeyTag.v10
    private static let v11 = CEFSafeStorageKeyTag.v11

    // MARK: The key this build's Chromium uses

    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.rc", "com.cmuxterm.app.debug.tag"])
    func chromiumKeepsUserDataDirProtectionEnabled(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 44, bundleIdentifier: bundle, environment: [:])
        #expect(!switches.arguments.contains { $0.contains(CEFSafeStorageKeyTag.userDataDirProtection) })
    }

    /// The shipped Info.plist's `CrProductDirName` names the root `CEFProfileStorage` gives each channel, so its
    /// Chromium uses `"v10"`: the key every build before #75865 wrote.
    /// The channels of scripts/verify-app-bundle-channel-metadata.sh, which also checks each one's `CrProductDirName`.
    @Test(arguments: ["com.cmuxterm.app", "com.cmuxterm.app.nightly", "com.cmuxterm.app.nightly.cmux-next",
                      "com.cmuxterm.app.nightly.cmux-next-stable", "com.cmuxterm.app.rc"])
    func everyShippedChannelUsesV10(bundle: String) throws {
        let support = URL(filePath: "/Users/someone/Library/Application Support")
        let root = CEFProfileStorage.forApplication(bundleIdentifier: bundle, applicationSupport: support).root
        let productDirName = try Self.infoPlistProductDirName().replacingOccurrences(of: "$(PRODUCT_BUNDLE_IDENTIFIER)", with: bundle)
        let switches = CEFSwitches.current(forkAPIVersion: 44, bundleIdentifier: bundle, environment: [:]).arguments
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: productDirName, applicationSupport: support,
                                            switches: switches) == Self.v10)
    }

    @Test func aRootChromiumDoesNotCountAsDefaultUsesV11() {
        let support = URL(filePath: "/Users/someone/Library/Application Support")
        let root = support.appending(path: "com.cmuxterm.app.nightly/Chromium")
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: nil, applicationSupport: support, switches: []) == Self.v11)
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: "com.cmuxterm.app.rc/Chromium",
                                            applicationSupport: support, switches: []) == Self.v11)
        // Chromium's FilePath equality keeps the name's trailing slash: not the default directory.
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: "com.cmuxterm.app.nightly/Chromium/",
                                            applicationSupport: support, switches: []) == Self.v11)
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: "com.cmuxterm.app.nightly/Chromium",
                                            applicationSupport: support, switches: []) == Self.v10)
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: nil, applicationSupport: support,
                                            switches: ["disable-features=Foo,KeychainKeyProviderUserDataDirProtection"]) == Self.v10)
    }

    /// With a symlink on the root's path, whether Chromium resolves it before comparing decides its key, and a wrong
    /// guess moves every value to the key Chromium deletes: the launch step then moves nothing at all.
    @Test func aSymlinkedAppFolderMovesNothing() throws {
        let real = try Self.folder()
        let support = try Self.folder()
        defer {
            try? FileManager.default.removeItem(at: real)
            try? FileManager.default.removeItem(at: support)
        }
        try FileManager.default.createSymbolicLink(at: support.appending(path: "com.cmuxterm.app.nightly"), withDestinationURL: real)
        let root = support.appending(path: "com.cmuxterm.app.nightly/Chromium")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appending(path: "Local State").path, contents: Data("{}".utf8))
        let productDirName = "com.cmuxterm.app.nightly/Chromium"
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: productDirName, applicationSupport: support, switches: []) == nil)
        let profile = root.appending(path: "Profile-S")
        let cookies = try #require(CEFKeyTagMigration.columns.first { $0.file == "Cookies" })
        try Self.seed(profile, cookies, rows: [("v10", Self.seal(cookies, key: Self.v10, password: Self.password)),
                                               ("v11", Self.seal(cookies, key: Self.v11, password: Self.password))])
        let before = try Self.snapshot(profile)
        let keychain = FakeKeychain(secret: Self.password)
        #expect(CEFKeyTagMigration.prepareKeychain(item: Self.item, root: root, switches: [], keychain: keychain,
                                                   productDirName: productDirName, applicationSupport: support) == .ownItemExists)
        #expect(try Self.snapshot(profile) == before)
        #expect(keychain.reads == 0)
    }

    /// Temporary folders live under `/var`, a symlink to `/private/var`: the paths compare as written, never standardized
    /// (`standardizedFileURL` drops `/private`, which made every launch here look like a foreign data dir).
    @Test func aResolvedRootUnderPrivateVarIsTheDefaultDirectory() throws {
        let support = try Self.folder()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(support.path(percentEncoded: false).hasPrefix("/private/"))
        let root = support.appending(path: "com.cmuxterm.app.nightly/Chromium")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: "com.cmuxterm.app.nightly/Chromium",
                                            applicationSupport: support, switches: []) == Self.v10)
    }

    /// The roll tripwire: a CEF roll to another Chromium major fails here until someone has read that Chromium's
    /// OSCrypt key choice and key list and updated `CEFSafeStorageKeyTag` (see `verifiedChromiumMajor`). Without it, a
    /// roll that changes the prefix, the salt or the condition that picks the key ships, and Chromium drops every
    /// value under the old key at its first launch, as #75865 did.
    @Test func theShippedChromiumIsTheOneWhoseKeyChoiceWasVerified() throws {
        let data = try Data(contentsOf: Self.repoRoot.appending(path: "scripts/cmux-next/cef-manifest.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let chromium = try #require(manifest["chromium"] as? String)
        let major = try #require(Int(chromium.split(separator: ".").first ?? ""))
        #expect(major == CEFSafeStorageKeyTag.verifiedChromiumMajor, """
            cef-manifest.json ships Chromium \(chromium); CEFSafeStorageKeyTag was verified against \
            \(CEFSafeStorageKeyTag.verifiedChromiumMajor). Read the new Chromium's keychain_key_provider.mm, \
            browser_process_impl.cc and chrome_paths*.cc: add any new tag and salt to `known`, update `active(...)`, \
            then raise `verifiedChromiumMajor`.
            """)
    }

    /// scripts/cmux-next/safe-storage-keys.json is what the nightly's saved-data check
    /// (scripts/cmux-next/safe_storage_keys.py) compares between the live nightly and the next one; it must say what
    /// this app does.
    @Test func theNightlyCheckReadsTheKeysThisAppUses() throws {
        let data = try Data(contentsOf: Self.repoRoot.appending(path: "scripts/cmux-next/safe-storage-keys.json"))
        let listed = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let keys = try #require(listed["keys"] as? [[String: String]])
        #expect(keys.map { [$0["tag"] ?? "", $0["salt"] ?? ""] }
            == CEFSafeStorageKeyTag.known.map { [String(decoding: $0.tag, as: UTF8.self), String(decoding: $0.salt, as: UTF8.self)] })
        #expect(listed["verified_chromium_major"] as? Int == CEFSafeStorageKeyTag.verifiedChromiumMajor)
        let shipped = try #require(listed["shipped_key"] as? String)
        let support = URL(filePath: "/Users/someone/Library/Application Support")
        let bundle = "com.cmuxterm.app.nightly"
        let root = CEFProfileStorage.forApplication(bundleIdentifier: bundle, applicationSupport: support).root
        let productDirName = try Self.infoPlistProductDirName().replacingOccurrences(of: "$(PRODUCT_BUNDLE_IDENTIFIER)", with: bundle)
        #expect(CEFSafeStorageKeyTag.active(root: root, productDirName: productDirName, applicationSupport: support,
                                            switches: [])?.description == shipped)
    }

    // MARK: No key change drops a row

    /// The regression test for #75865 and #76493: whichever known key the previous build wrote and whichever this
    /// build uses, every value of every encrypted column written with cmux's password decrypts under this build's
    /// key after the pre-start step, values already under it keep their bytes, and values another password wrote are
    /// left as they are.
    @Test(arguments: CEFSafeStorageKeyTag.known.flatMap { previous in CEFSafeStorageKeyTag.known.map { (previous, $0) } })
    func aKeyChangeLeavesNoRowChromiumWouldDrop(previous: CEFSafeStorageKey, current: CEFSafeStorageKey) throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: "Profile-A")
        for column in CEFKeyTagMigration.columns {
            try Self.seed(profile, column, rows: [
                ("previous", Self.seal(column, key: previous, password: Self.password)),
                ("current", Self.seal(column, key: current, password: Self.password)),
                ("foreign", Self.seal(column, key: previous, password: Self.foreignPassword)),
            ])
        }
        let before = try Self.snapshot(profile)
        let changed = previous != current
        // Without the step, this build's Chromium would drop each column's "previous" value when the key changed.
        #expect(try Self.droppedOwnRows(profile, under: current).count == (changed ? CEFKeyTagMigration.columns.count : 0))

        let outcome = CEFKeyTagMigration.run(root: root, target: current, password: Self.password)

        #expect(outcome == (changed ? .migrated(rekeyed: CEFKeyTagMigration.columns.count) : .done))
        #expect(try Self.droppedOwnRows(profile, under: current).isEmpty)
        let after = try Self.snapshot(profile)
        for column in CEFKeyTagMigration.columns {
            let name = "\(column.file) \(column.table).\(column.column)"
            let rows = try #require(after[name])
            #expect(rows["current"] == before[name]?["current"], "\(name): a value under this build's key was rewritten")
            #expect(rows["foreign"] == before[name]?["foreign"], "\(name): another password's value was rewritten")
            #expect(Self.open(rows["previous"], column, key: current, password: Self.password) == Self.plaintext(column),
                    "\(name): the previous build's value is not readable under \(current)")
        }
    }

    /// The real history: a pre-159 build wrote "v10", the #75865 build used "v11", the #76493 build uses "v10" again.
    @Test func theCEF159HistoryKeepsEveryValue() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: "Profile-B")
        for column in CEFKeyTagMigration.columns {
            try Self.seed(profile, column, rows: [("value", Self.seal(column, key: Self.v10, password: Self.password))])
        }
        for build in [Self.v11, Self.v10, Self.v10] {
            _ = CEFKeyTagMigration.run(root: root, target: build, password: Self.password)
            #expect(try Self.droppedOwnRows(profile, under: build).isEmpty)
        }
        for column in CEFKeyTagMigration.columns {
            let value = try Self.snapshot(profile)["\(column.file) \(column.table).\(column.column)"]?["value"]
            #expect(Self.open(value, column, key: Self.v10, password: Self.password) == Self.plaintext(column))
        }
    }

    /// Today's profiles: "v10" rows from before #75865 stay byte for byte, and "v11" rows of the 159 window are
    /// readable again under the "v10" key a shipped channel uses.
    @Test func aShippedChannelKeepsV10AndRecoversThe159Window() throws {
        let support = try Self.root()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = CEFProfileStorage.forApplication(bundleIdentifier: "com.cmuxterm.app.nightly", applicationSupport: support).root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appending(path: "Local State").path, contents: Data("{}".utf8))
        let profile = root.appending(path: "Profile-8E5C0D1F-0000-0000-0000-000000000000")
        let cookies = try #require(CEFKeyTagMigration.columns.first { $0.file == "Cookies" })
        let old = Self.seal(cookies, key: Self.v10, password: Self.password)
        try Self.seed(profile, cookies, rows: [("old", old), ("window", Self.seal(cookies, key: Self.v11, password: Self.password))])
        let keychain = FakeKeychain(secret: Self.password)

        let outcome = CEFKeyTagMigration.prepareKeychain(
            item: Self.item, root: root, switches: [], keychain: keychain,
            productDirName: try Self.infoPlistProductDirName().replacingOccurrences(of: "$(PRODUCT_BUNDLE_IDENTIFIER)", with: "com.cmuxterm.app.nightly"),
            applicationSupport: support)

        #expect(outcome == .ownItemExists)
        let rows = try #require(try Self.snapshot(profile)["Cookies cookies.encrypted_value"])
        #expect(rows["old"] == old)
        #expect(Self.open(rows["window"], cookies, key: Self.v10, password: Self.password) == Self.plaintext(cookies))
        #expect(try Self.droppedOwnRows(profile, under: Self.v10).isEmpty)
    }

    // MARK: When the step reads the keychain, and what it leaves alone

    @Test func theUsualLaunchReadsNoPassword() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let cookies = try #require(CEFKeyTagMigration.columns.first { $0.file == "Cookies" })
        try Self.seed(root.appending(path: "Profile-4"), cookies, rows: [("old", Self.seal(cookies, key: Self.v10, password: Self.password))])
        var reads = 0
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: { reads += 1; return Self.password }()) == .done)
        #expect(reads == 0)
    }

    /// A rollback or another copy writes the other key again; the next launch moves it too (no "done" marker).
    @Test func valuesAnotherBuildWritesLaterMoveToo() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: "Profile-5")
        let cookies = try #require(CEFKeyTagMigration.columns.first { $0.file == "Cookies" })
        try Self.seed(profile, cookies, rows: [("first", Self.seal(cookies, key: Self.v11, password: Self.password))])
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: Self.password) == .migrated(rekeyed: 1))
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: Self.password) == .done)
        try Self.seed(profile, cookies, rows: [("second", Self.seal(cookies, key: Self.v11, password: Self.password))])
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: Self.password) == .migrated(rekeyed: 1))
        #expect(try Self.droppedOwnRows(profile, under: Self.v10).isEmpty)
    }

    @Test func aValueThatDecryptsToNoiseStaysAsItIs() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: "Profile-6")
        let logins = try #require(CEFKeyTagMigration.columns.first { $0.file == "Login Data" && $0.table == "logins" })
        let key = CEFKeyTagMigration.deriveKey(Self.password, salt: Self.v11.salt)
        let noise = Self.v11.tag + CEFKeyTagMigration.encrypt(key: key, data: Data([0xFF, 0xFE, 0x80, 0x00]))!
        try Self.seed(profile, logins, rows: [("noise", noise)])
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: Self.password) == .migrated(rekeyed: 0))
        #expect(try Self.snapshot(profile)["Login Data logins.password_value"]?["noise"] == noise)
    }

    @Test func strictPaddingRejectsCorruptPaddingBytes() {
        let key = CEFKeyTagMigration.deriveKey(Self.password, salt: Self.v11.salt)
        let valid = CEFKeyTagMigration.encrypt(key: key, data: Data("abc".utf8))!
        #expect(CEFKeyTagMigration.decrypt(key: key, data: valid) == Data("abc".utf8))
        var tampered = valid
        tampered[0] ^= 0xFF
        #expect(CEFKeyTagMigration.decrypt(key: key, data: tampered) == nil)
    }

    @Test func aFreshRootIsLeftAlone() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "keytag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: Self.password) == .freshProfile)
    }

    @Test func aLockedDatabaseIsTriedAgainNextLaunch() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let cookies = try #require(CEFKeyTagMigration.columns.first { $0.file == "Cookies" })
        let profile = root.appending(path: "Profile-3")
        try Self.seed(profile, cookies, rows: [("new", Self.seal(cookies, key: Self.v11, password: Self.password))])
        var holder: OpaquePointer?
        #expect(sqlite3_open(profile.appending(path: "Cookies").path, &holder) == SQLITE_OK)
        #expect(sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: Self.password) == .incomplete(rekeyed: 0))
        sqlite3_exec(holder, "ROLLBACK", nil, nil, nil)
        sqlite3_close(holder)
        #expect(CEFKeyTagMigration.run(root: root, target: Self.v10, password: Self.password) == .migrated(rekeyed: 1))
    }

    @Test(arguments: ["Default", "Profile-8"])
    func prepareKeychainMigratesCookiesAfterLocalStateLoss(directory: String) throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appending(path: directory)
        let cookies = try #require(CEFKeyTagMigration.columns.first { $0.file == "Cookies" })
        try Self.seed(profile, cookies, rows: [("site", Self.seal(cookies, key: Self.v11, password: Self.password))])
        let keychain = FakeKeychain(secret: Self.password)
        #expect(CEFKeyTagMigration.prepareKeychain(item: Self.item, root: root, switches: [], keychain: keychain,
                                                   productDirName: root.lastPathComponent,
                                                   applicationSupport: root.deletingLastPathComponent()) == .ownItemExists)
        let row = try Self.snapshot(profile)["Cookies cookies.encrypted_value"]?["site"]
        #expect(Self.open(row, cookies, key: Self.v10, password: Self.password) == Self.plaintext(cookies))
    }

    @Test func prepareKeychainReadsThePasswordOnlyWhenARowMoves() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let cookies = try #require(CEFKeyTagMigration.columns.first { $0.file == "Cookies" })
        try Self.seed(root.appending(path: "Profile-8"), cookies, rows: [("site", Self.seal(cookies, key: Self.v11, password: Self.password))])
        let keychain = FakeKeychain(secret: Self.password)
        func launch() -> CEFKeychainMigration.Outcome {
            CEFKeyTagMigration.prepareKeychain(item: Self.item, root: root, switches: [], keychain: keychain,
                                               productDirName: root.lastPathComponent,
                                               applicationSupport: root.deletingLastPathComponent())
        }
        #expect(launch() == .ownItemExists)
        #expect(keychain.reads == 1)
        #expect(launch() == .ownItemExists)
        #expect(keychain.reads == 1)
    }

    @Test func runtimeRunsTheKeyStepBeforeCefInitialize() throws {
        let cef = Self.repoRoot.appending(path: "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF")
        let runtime = try String(contentsOf: cef.appending(path: "CEFRuntime.swift"), encoding: .utf8)
        let keychain = try String(contentsOf: cef.appending(path: "CEFKeychainItem.swift"), encoding: .utf8)
        #expect(runtime.contains("CEFKeychainMigration.prepareForStartup("))
        #expect(keychain.contains("CEFKeyTagMigration.prepareKeychain("))
        let awaitKeychain = try #require(runtime.range(of: "await keychain?.value"))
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

    private typealias Column = (file: String, table: String, column: String, plaintext: CEFKeyTagMigration.Plaintext)
    private static let host = "site.example"

    private static var repoRoot: URL {
        var url = URL(filePath: #filePath)
        for _ in 0 ..< 6 { url.deleteLastPathComponent() }
        return url
    }

    private static func infoPlistProductDirName() throws -> String {
        let data = try Data(contentsOf: repoRoot.appending(path: "Resources/Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try #require(plist["CrProductDirName"] as? String)
    }

    /// A new temporary folder, symlinks resolved (`/var` is `/private/var`), as Chromium's `DIR_USER_DATA` would be.
    private static func folder() throws -> URL {
        let made = FileManager.default.temporaryDirectory.appending(path: "keytag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        let resolved = try #require(realpath(made.path, nil))
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }

    private static func root() throws -> URL {
        let root = try folder()
        FileManager.default.createFile(atPath: root.appending(path: "Local State").path, contents: Data("{}".utf8))
        return root
    }

    /// The plaintext Chromium stores in `column` (a cookie: SHA-256 of its host, then its value).
    private static func plaintext(_ column: Column) -> Data {
        switch column.plaintext {
        case .cookie: sha256(Data(host.utf8)) + Data("session-\(column.file)".utf8)
        case .text: Data("secret \(column.table)".utf8)
        case .hash32: sha256(Data("https://duckduckgo.com/?q={searchTerms}".utf8))
        case .bytes: Data([0x08, 0x96, 0x01, 0x12, 0x00, 0xFF, 0x80])
        }
    }

    private static func seal(_ column: Column, key: CEFSafeStorageKey, password: Data) -> Data {
        key.tag + CEFKeyTagMigration.encrypt(key: CEFKeyTagMigration.deriveKey(password, salt: key.salt), data: plaintext(column))!
    }

    /// `value`'s plaintext when Chromium with `key` (and cmux's password) reads it, or nil when Chromium drops it.
    private static func open(_ value: Data?, _ column: Column, key: CEFSafeStorageKey, password: Data) -> Data? {
        guard let value, value.starts(with: key.tag),
              let plain = CEFKeyTagMigration.decrypt(key: CEFKeyTagMigration.deriveKey(password, salt: key.salt), data: value.dropFirst(3))
        else { return nil }
        if column.plaintext == .cookie, plain.prefix(32) != sha256(Data(host.utf8)) { return nil }
        return plain
    }

    /// The rows written with cmux's password ("foreign" rows excluded) that Chromium with `key` would drop.
    private static func droppedOwnRows(_ profile: URL, under key: CEFSafeStorageKey) throws -> [String] {
        let snapshot = try snapshot(profile)
        return CEFKeyTagMigration.columns.flatMap { column -> [String] in
            let name = "\(column.file) \(column.table).\(column.column)"
            return (snapshot[name] ?? [:]).compactMap { label, value in
                label == "foreign" || open(value, column, key: key, password: password) != nil ? nil : "\(name) \(label)"
            }
        }
    }

    private static func database(_ profile: URL, _ column: Column) throws -> URL {
        let db = profile.appending(path: column.file)
        try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cookie = column.plaintext == .cookie
        try exec(db, "CREATE TABLE IF NOT EXISTS \"\(column.table)\" (id INTEGER PRIMARY KEY, label TEXT"
            + (cookie ? ", host_key TEXT NOT NULL, name TEXT NOT NULL" : "") + ", \"\(column.column)\" BLOB)")
        return db
    }

    private static func seed(_ profile: URL, _ column: Column, rows: [(label: String, value: Data)]) throws {
        let db = try database(profile, column)
        let cookie = column.plaintext == .cookie
        for row in rows {
            let sql = "INSERT INTO \"\(column.table)\" (label, \"\(column.column)\"" + (cookie ? ", host_key, name" : "")
                + ") VALUES (?, ?" + (cookie ? ", '\(host)', 'sid'" : "") + ")"
            try insert(db, sql, label: row.label, row.value)
        }
    }

    /// Every seeded value, by "<file> <table>.<column>" and row label.
    private static func snapshot(_ profile: URL) throws -> [String: [String: Data]] {
        var result: [String: [String: Data]] = [:]
        for column in CEFKeyTagMigration.columns {
            let db = profile.appending(path: column.file)
            guard FileManager.default.fileExists(atPath: db.path) else { continue }
            var handle: OpaquePointer?
            guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
            defer { sqlite3_close(handle) }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT label, \"\(column.column)\" FROM \"\(column.table)\"", -1, &statement, nil) == SQLITE_OK
            else { sqlite3_finalize(statement); continue }
            defer { sqlite3_finalize(statement) }
            var rows: [String: Data] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                let label = String(cString: sqlite3_column_text(statement, 0))
                let length = Int(sqlite3_column_bytes(statement, 1))
                rows[label] = length == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, 1), count: length)
            }
            result["\(column.file) \(column.table).\(column.column)"] = rows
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

    private static func insert(_ db: URL, _ sql: String, label: String, _ value: Data) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, label, -1, transient)
        _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure() }
    }

    private struct Failure: Error {}
}
