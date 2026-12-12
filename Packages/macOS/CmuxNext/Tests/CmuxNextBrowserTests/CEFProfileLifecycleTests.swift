import AppKit
@testable import CmuxNextBrowser
import CmuxNextCompat
import CommonCrypto
import Foundation
import SQLite3
import Testing

/// A Chromium profile root's life on disk across launches, updates, crashes and a second instance (RFD 0125 D12;
/// Leo, 2026-12-10: "speaking of that stuff, i remember cookies kept breaking with updates to chromium. we want to make
/// sure all that has good lifecycles and states and stuff"). Each test drives the real launch step before
/// `CefInitialize` (`CEFRuntime.profileStep`: cmux's own keychain item, the root's owner in Rust, the key-tag
/// re-encryption where the owner's plan allows it) on a temporary root, never a real profile.
@MainActor @Suite(.serialized) struct CEFProfileLifecycleTests {
    /// (a) The first instance holds the root; a second one on the same root does not get it: its Chromium runs on a
    /// throwaway root, and nothing of the held root changes.
    @Test func aSecondInstanceOnTheSameRootDoesNotGetTheProfile() throws {
        let fixture = try Fixture()
        try fixture.seedCookies(persistent: 3)
        let first = fixture.launch()
        #expect(first.owner != nil, "this build has no profile root owner (cmux-browser-profile)")
        #expect(first.launch.mode == .normal)
        let held = try fixture.files()

        let second = fixture.launch(ephemeral: fixture.base.appending(path: "second/Chromium"))
        #expect(second.launch.mode == .heldElsewhere)
        #expect(second.launch.chromiumRoot != fixture.root)
        #expect(second.launch.mockKeychain)
        #expect(try fixture.files() == held, "the second instance changed the held root")
        withExtendedLifetime(first.owner) {}
    }

    /// (b) A root a newer Chromium wrote is never opened in place: this engine runs on a downgrade copy, and the
    /// original (stores and stamp) stays byte for byte for the newer build.
    @Test func aProfileANewerChromiumWroteIsNotOpenedInPlace() throws {
        let fixture = try Fixture()
        try fixture.seedCookies(persistent: 5)
        try fixture.writeStamp(chromiumMajor: Fixture.chromiumMajor + 1, keyCheck: "", persistentCookies: 5)
        let before = try fixture.files()
        let stampBefore = try Data(contentsOf: fixture.stamp)

        let step = fixture.launch()
        #expect(step.launch.mode == .downgradeCopy)
        #expect(step.launch.chromiumRoot.standardizedFileURL != fixture.root.standardizedFileURL)
        #expect(step.launch.notice != nil)
        #expect(try fixture.files() == before, "the newer engine's root changed")
        #expect(try Data(contentsOf: fixture.stamp) == stampBefore, "the newer engine's stamp changed")
        #expect(FileManager.default.fileExists(atPath: step.launch.chromiumRoot.appending(path: Fixture.profile + "/Network/Cookies").path))
        // The copy is not Chromium's default folder: it keeps the original's key, so no row of the copy is dropped.
        var switches = CEFSwitches.current(forkAPIVersion: 40, bundleIdentifier: Fixture.bundleID, environment: [:])
        CEFRuntime.apply(step.launch, to: &switches)
        #expect(switches.arguments.contains("disable-features=" + CEFSafeStorageKeyTag.userDataDirProtection))
    }

    /// (c) The Safe Storage key changed since the root was written (the item was replaced, a new signing identity):
    /// Chromium starts with encryption unavailable, so it keeps every row instead of deleting what it cannot decrypt,
    /// and the stores are not touched before it starts.
    @Test func aChangedSafeStorageKeyStartsChromiumWithEncryptionUnavailable() throws {
        let fixture = try Fixture()
        try fixture.seedCookies(persistent: 4)
        let written = CEFProfileLifecycle.keyCheck(password: Data("the old password".utf8), keyTag: CEFSafeStorageKeyTag.v10)
        try fixture.writeStamp(chromiumMajor: Fixture.chromiumMajor, keyCheck: written, persistentCookies: 4)
        let cookies = try Data(contentsOf: fixture.cookies)

        let step = fixture.launch(password: Data("a new password".utf8))
        #expect(step.launch.mode == .refused)
        #expect(step.launch.encryptionUnavailable)
        var switches = CEFSwitches.current(forkAPIVersion: 40, bundleIdentifier: Fixture.bundleID, environment: [:])
        CEFRuntime.apply(step.launch, to: &switches)
        #expect(switches.arguments.contains("use-mock-keychain"))
        #expect(switches.arguments.contains(CEFSwitches.mockKeychainUnavailable))
        #expect(try Data(contentsOf: fixture.cookies) == cookies, "a store changed before Chromium started")
        // Quit and relaunch with the same changed key: still refused, the stamp keeps the old key's verifier.
        step.owner?.close(counts: nil)
        #expect(fixture.launch(password: Data("a new password".utf8)).launch.mode == .refused,
                "a refused launch's close moved the stamp to the changed key; the next launch would drop every row")

        // The same key: Chromium opens the root with it.
        let same = try Fixture()
        try same.seedCookies(persistent: 4)
        try same.writeStamp(chromiumMajor: Fixture.chromiumMajor, keyCheck: written, persistentCookies: 4)
        #expect(same.launch(password: Data("the old password".utf8)).launch.mode == .normal)
    }

    /// (d) The process died in the middle of a migration (no clean close, the migration marker on disk): the next
    /// launch restores every store from the snapshot taken before it, then opens.
    @Test func aCrashMidMigrationRestoresFromTheSnapshot() throws {
        let fixture = try Fixture()
        try fixture.seedCookies(persistent: 6)
        try fixture.writeStamp(chromiumMajor: Fixture.chromiumMajor - 1, keyCheck: "", persistentCookies: 6)
        let original = try Data(contentsOf: fixture.cookies)

        // A launch of the new engine begins its migration, half rewrites a store, and dies (no commit, no close).
        do {
            let owner = try #require(CEFProfileOwner(identity: fixture.identity), "this build has no profile root owner")
            #expect(owner.acquire().state == "locked")
            #expect(owner.plan(fixture.engine()).object["kind"] as? String == "migrate")
            #expect(owner.beginMigration().error == nil)
            try fixture.exec("DELETE FROM cookies WHERE rowid % 2 = 0")
            #expect(try Data(contentsOf: fixture.cookies) != original)
        }

        let step = fixture.launch()
        #expect(step.launch.plan == "corrupt_recovering")
        #expect(step.launch.mode == .normal)
        #expect(try Data(contentsOf: fixture.cookies) == original, "the store was not restored from the snapshot")
        #expect(fixture.persistentCookies() == 6)
    }

    /// (e) After an update, Chromium kept far fewer cookies than the last clean close: the detector reports the drop
    /// (counts and versions only). A Clear Browsing Data in between is the person's own, never reported.
    @Test func aCookieDropAfterAnUpdateIsReportedAndClearBrowsingDataIsNot() throws {
        let fixture = try Fixture()
        try fixture.seedCookies(persistent: 10)
        try fixture.writeStamp(chromiumMajor: Fixture.chromiumMajor, keyCheck: "", persistentCookies: 100, appVersion: "1.0 (1)")
        let step = fixture.launch()
        let owner = try #require(step.owner, "this build has no profile root owner")
        #expect(step.launch.mode == .normal)

        let counts = try #require(CEFProfileLifecycle.persistentCookieCounts(root: fixture.root))
        #expect(counts == [Fixture.profile: 10])
        let found = try #require(owner.checkAfterOpen(counts: counts), "a drop from 100 to 10 cookies was not reported")
        let drop = try #require(BrowserProfileCookieDrop(detector: found))
        #expect(drop.before == 100)
        #expect(drop.after == 10)
        #expect(drop.fromAppVersion == "1.0 (1)")
        #expect(drop.toChromiumMajor == Fixture.chromiumMajor)
        // What crash reporting gets: counts and versions, no site.
        #expect(drop.failure.kind == .profileCookieDrop)
        #expect(drop.failure.site == nil)
        #expect(drop.failure.code == 90)

        #expect(owner.recordClear(profileFolder: Fixture.profile))
        #expect(owner.checkAfterOpen(counts: counts) == nil, "a Clear Browsing Data was reported as a drop")
    }

    /// (f) The cookie stores reach disk on sleep and on an update's relaunch, not only at quit.
    @Test func cookiesFlushOnSleepAndOnUpdateRelaunch() async throws {
        FlushSpy.reset()
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-flush-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = CEFRuntime(shim: try FlushSpy.library(), storage: CEFProfileStorage(root: root))
        let workspace = NotificationCenter()
        let app = NotificationCenter()
        runtime.profileSession.startFlushes(runtime: runtime, workspace: workspace, app: app)
        defer { runtime.profileSession.stopFlushes() }

        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        for _ in 0 ..< 50 where FlushSpy.flushes == 0 { await Task.yield() }
        #expect(FlushSpy.flushes == 1, "no cookie flush before sleep")

        await runtime.shutdown(timeout: .milliseconds(200), stopsEngine: false, beforeEngineStop: {})
        #expect(FlushSpy.flushes == 2, "no cookie flush at an update's relaunch")
    }

    /// The flush policy is the owner's: quit, sleep and an update relaunch always; resign active and the periodic
    /// timer only after their intervals.
    @Test func theFlushPolicyComesFromTheOwner() {
        #expect(CEFProfileOwner.flushDue(.sleep, since: .zero))
        #expect(CEFProfileOwner.flushDue(.updateRelaunch, since: .zero))
        #expect(!CEFProfileOwner.flushDue(.periodic, since: .seconds(10)))
        #expect(CEFProfileOwner.flushDue(.periodic, since: .seconds(300)))
        #expect(!CEFProfileOwner.flushDue(.appResignActive, since: .seconds(5)))
        #expect(CEFProfileOwner.flushDue(.appResignActive, since: nil))
    }
}

/// A temporary `Application Support/<bundle>/Chromium` with one profile's cookie store, and the launch step on it.
@MainActor
private struct Fixture {
    static let bundleID = "com.cmuxterm.app.next.lifecycle-test"
    static let chromiumMajor = 159
    static let profile = "Profile-" + UUID(uuidString: "00000000-0000-4000-8000-000000000001")!.uuidString

    let base: URL
    var root: URL { base.appending(path: "Application Support/\(Self.bundleID)/Chromium", directoryHint: .isDirectory) }
    var applicationSupport: URL { base.appending(path: "Application Support", directoryHint: .isDirectory) }
    var framework: URL { base.appending(path: "Chromium Embedded Framework.framework", directoryHint: .isDirectory) }
    var cookies: URL { root.appending(path: Self.profile + "/Network/Cookies") }
    var stamp: URL { root.deletingLastPathComponent().appending(path: "Chromium Lifecycle/stamp.json") }
    var identity: CEFProfileLifecycle.Identity { .init(root: root, bundleID: Self.bundleID, appVersion: "2.0 (2)") }

    init() throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "profile-lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        let resolved = try #require(realpath(made.path, nil))
        defer { free(resolved) }
        base = URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: Self.profile + "/Network"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appending(path: "Local State").path, contents: Data("{}".utf8))
        try FileManager.default.createDirectory(at: framework.appending(path: "Resources"), withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleShortVersionString": "\(Self.chromiumMajor).0.0.0"]
        info.write(to: framework.appending(path: "Resources/Info.plist"), atomically: true)
    }

    func engine() -> CEFProfileLifecycle.Engine {
        .init(chromiumMajor: Self.chromiumMajor, cefVersion: "\(Self.chromiumMajor).0.0.0", keyTag: "v10", keyCheck: "")
    }

    /// The real step before `CefInitialize`, with cmux's own item holding `password`.
    func launch(password: Data = Data("the old password".utf8), ephemeral: URL? = nil) -> CEFProfileStep {
        CEFProfileLifecycle.profileStep(identity: identity, frameworkDirectory: framework,
                               item: CEFKeychainItem(service: CEFKeychainItem.service, account: Self.bundleID), switches: [],
                               useMockKeychain: false, keychain: Keychain(secret: password),
                               ephemeralRoot: ephemeral ?? base.appending(path: "ephemeral/Chromium"),
                               productDirName: "\(Self.bundleID)/Chromium", applicationSupport: applicationSupport)
    }

    /// Chromium 159's cookie store with `persistent` persistent rows and one session row.
    func seedCookies(persistent: Int) throws {
        try exec("""
            CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
            INSERT INTO meta VALUES('version', '24'), ('last_compatible_version', '24');
            CREATE TABLE cookies(creation_utc INTEGER NOT NULL, host_key TEXT NOT NULL, top_frame_site_key TEXT NOT NULL,
              name TEXT NOT NULL, value TEXT NOT NULL, encrypted_value BLOB NOT NULL, path TEXT NOT NULL,
              expires_utc INTEGER NOT NULL, is_secure INTEGER NOT NULL, is_httponly INTEGER NOT NULL,
              last_access_utc INTEGER NOT NULL, has_expires INTEGER NOT NULL, is_persistent INTEGER NOT NULL,
              priority INTEGER NOT NULL, samesite INTEGER NOT NULL, source_scheme INTEGER NOT NULL, source_port INTEGER NOT NULL,
              last_update_utc INTEGER NOT NULL, source_type INTEGER NOT NULL, has_cross_site_ancestor INTEGER NOT NULL);
            """)
        for index in 0 ... persistent {
            let isPersistent = index < persistent ? 1 : 0
            try exec("INSERT INTO cookies VALUES(\(index), 'site\(index).example', '', 'sid', '', X'7631300102', '/', 0, 1, 1, 0, \(isPersistent), \(isPersistent), 1, 0, 2, 443, 0, 0, 0)")
        }
    }

    /// A stamp as a clean close of `chromiumMajor` left it.
    func writeStamp(chromiumMajor: Int, keyCheck: String, persistentCookies: Int, appVersion: String = "1.0 (1)") throws {
        let written = Int(Date().timeIntervalSince1970 * 1000) - 60_000
        let stamp: [String: Any] = [
            "stamp_version": 1, "chromium_major": chromiumMajor, "cef_version": "\(chromiumMajor).0.0", "app_version": appVersion,
            "bundle_id": Self.bundleID, "key_tag": "v10", "key_check": keyCheck,
            "profiles": [Self.profile: ["cookie_db": ["version": 24, "last_compatible_version": 24],
                                        "persistent_cookies": persistentCookies]],
            "clean_close": true, "state": "closed", "written_at": "2026-12-10T00:00:00Z", "written_at_ms": written,
        ]
        try FileManager.default.createDirectory(at: stamp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: stamp).write(to: stamp)
    }

    /// Every file under the root, by relative path.
    func files() throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            result[String(url.path.dropFirst(root.path.count))] = try Data(contentsOf: url)
        }
        return result
    }

    func exec(_ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(cookies.path, &handle) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure() }
    }

    func persistentCookies() -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(cookies.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM cookies WHERE is_persistent = 1", -1, &statement, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int(statement, 0)) : -1
    }

    struct Failure: Error {}
}

/// cmux's own item, holding one password.
private final class Keychain: CEFKeychainAccess, @unchecked Sendable {
    let secret: Data
    init(secret: Data) { self.secret = secret }
    func defaultKeychainMissing() -> Bool { false }
    func exists(service: String, account: String) -> Bool { true }
    func readWithoutUI(service: String, account: String) -> Data? { secret }
    func add(service: String, account: String, secret: Data) -> OSStatus { errSecDuplicateItem }
}

/// A shim whose `cmux_shim_flush_cookie_stores` counts its calls and answers at once.
@MainActor
private enum FlushSpy {
    nonisolated(unsafe) static var flushes = 0

    static func reset() { flushes = 0 }

    static func library() throws -> CEFShimLibrary {
        let flush: @convention(c) (Int32) -> Int32 = { _ in
            FlushSpy.flushes += 1
            return 0
        }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_flush_cookie_stores": unsafeBitCast(flush, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
