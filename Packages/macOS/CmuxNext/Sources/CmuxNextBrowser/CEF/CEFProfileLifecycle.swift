import CmuxNextCompat
import CommonCrypto
import Foundation
import os
import SQLite3

/// What one launch's Chromium gets after the profile root's owner decided (RFD 0125 D12, `cmux-browser-profile`).
///
/// Rust decides every step of a profile root's life on disk: the single-writer lock, the stamp of the engine and key
/// that last wrote it, the snapshot before a migration, the downgrade copy, the recovery after a crash mid-migration
/// and the cookie-drop detector. Swift only gathers what Rust cannot know (the engine's versions, a verifier of the
/// Safe Storage key), runs the keychain work and the CEF calls a decision names, and reports.
nonisolated struct CEFProfileLaunch: Equatable, Sendable {
    enum Mode: String, Equatable, Sendable {
        /// No owner in this build (the app FFI has no `cmux-browser-profile`): Chromium opens the root as before.
        case unmanaged
        /// Chromium opens the root with its key.
        case normal
        /// A newer engine wrote the root: Chromium runs on a copy and the original stays byte for byte.
        case downgradeCopy
        /// The Safe Storage key changed since the root was written: Chromium starts with encryption unavailable, so
        /// it drops no row it cannot decrypt.
        case refused
        /// Another instance holds the root: this one's Chromium runs on a throwaway profile and never opens the root.
        case heldElsewhere
    }

    var mode: Mode
    /// The folder Chromium gets as `root_cache_path`.
    var chromiumRoot: URL
    /// The plan's `kind` as Rust named it (`open`, `migrate`, ...), for the log and `debug.cef`.
    var plan: String
    /// The stores a crash recovery restored from a snapshot (`<profile>/<file>`).
    var restored: [String] = []

    /// Chromium must start with `--use-mock-keychain --cmux-mock-keychain-unavailable`: no key encrypts, so
    /// `cmux_cookies_keep_undecryptable` keeps every row.
    var encryptionUnavailable: Bool { mode == .refused }
    /// Chromium reads no keychain item at all (a throwaway profile).
    var mockKeychain: Bool { mode == .heldElsewhere }

    /// The line the first browser tab shows once, or nil.
    var notice: String? {
        switch mode {
        case .unmanaged, .normal: nil
        case .downgradeCopy: Strings.cefProfileDowngradeCopy
        case .refused: Strings.cefProfileKeyChanged
        case .heldElsewhere: Strings.cefProfileHeldElsewhere
        }
    }

    static func unmanaged(_ root: URL) -> CEFProfileLaunch {
        CEFProfileLaunch(mode: .unmanaged, chromiumRoot: root, plan: "unmanaged")
    }
}

/// The launch step before `CefInitialize` (``prepare(identity:engine:ephemeralRoot:migrate:)``), the key verifier,
/// and the flush policy's events.
nonisolated enum CEFProfileLifecycle {
    /// The root and who opens it.
    struct Identity: Sendable {
        var root: URL
        var bundleID: String
        var appVersion: String

        /// This app: its bundle id and `CFBundleShortVersionString (CFBundleVersion)`.
        static func current(root: URL, bundle: Bundle = .main) -> Identity {
            let info = bundle.infoDictionary ?? [:]
            let short = info["CFBundleShortVersionString"] as? String ?? "0"
            let build = info["CFBundleVersion"] as? String
            return Identity(root: root, bundleID: bundle.bundleIdentifier ?? "com.cmuxterm.app.next",
                            appVersion: build.map { "\(short) (\($0))" } ?? short)
        }
    }

    /// The engine about to start on the root, as Rust's `EngineInfo` reads it.
    struct Engine: Encodable, Equatable, Sendable {
        var chromiumMajor: Int
        var cefVersion: String
        /// "v10" or "v11" (``CEFSafeStorageKeyTag``).
        var keyTag: String
        /// ``keyCheck(password:keyTag:)``; empty when the app could not read its key (never compared then).
        var keyCheck: String

        enum CodingKeys: String, CodingKey {
            case chromiumMajor = "chromium_major", cefVersion = "cef_version", keyTag = "key_tag", keyCheck = "key_check"
        }

        /// From `cef_version_info` of the mapped framework.
        static func from(_ versions: BrowserEngineVersions, keyTag: String, keyCheck: String) -> Engine? {
            guard let chromium = versions.chromium, let major = Int(chromium.prefix { $0 != "." }), major > 0 else { return nil }
            return Engine(chromiumMajor: major, cefVersion: versions.cef ?? "", keyTag: keyTag, keyCheck: keyCheck)
        }
    }

    /// The events at which the app may flush the cookie stores (Rust's `CmuxBrowserProfileFlushEvent`, same order).
    enum FlushEvent: UInt32, Sendable, CaseIterable {
        case quit = 0, sleep, updateRelaunch, appResignActive, periodic
    }

    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.profile")
    /// How long a launch waits for another instance to hand the root over (its quit's close) before it runs on a
    /// throwaway root.
    static let heldElsewhereWait = 2_000

    /// The throwaway root of a process whose real root another instance holds: in the temporary folder, this
    /// process's own, removed at quit.
    static func ephemeralRoot(pid: Int32 = getpid()) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "cmux-browser-ephemeral-\(pid)", directoryHint: .isDirectory)
            .appending(path: "Chromium", directoryHint: .isDirectory)
    }

    /// Asks the owner what to do with `identity`'s root for `engine` and does it, before `CefInitialize`:
    ///
    /// - `open`: Chromium opens the root.
    /// - `migrate`: a snapshot (`begin_migration`), then `migrate` (the key-tag re-encryption), then `commit`, or
    ///   `rollback` when it failed (the snapshot comes back byte for byte; Rust then plans `refused`).
    /// - `corrupt_recovering`: Rust restores from the snapshot and plans again.
    /// - `downgrade_copy`, `refused`: `open` says which folder and whether encryption is unavailable.
    /// - held by another instance: a throwaway root at `ephemeralRoot`; the real root is never opened.
    ///
    /// Blocking file work: off the main thread. Returns the owner to keep until quit (nil: none).
    static func prepare(identity: Identity, engine: Engine?, ephemeralRoot: URL,
                        migrate: () -> Bool) -> (CEFProfileOwner?, CEFProfileLaunch) {
        guard let engine, let owner = CEFProfileOwner(identity: identity) else {
            // No owner in this build or no engine version: as before, and the re-encryption still runs each launch.
            _ = migrate()
            return (nil, .unmanaged(identity.root))
        }
        var acquired = owner.acquire()
        if acquired.state == "held_elsewhere" {
            // A relaunch can come while the last process is still in CefShutdown: its close hands the root over.
            acquired = owner.waitForRelease(milliseconds: heldElsewhereWait)
        }
        guard acquired.state != "held_elsewhere" else {
            let holder = acquired.object["holder"] as? [String: Any]
            logger.notice("profile root held by pid \(String(describing: holder?["pid"]), privacy: .public); a throwaway profile this launch")
            return (owner, CEFProfileLaunch(mode: .heldElsewhere, chromiumRoot: ephemeralRoot, plan: "held_elsewhere"))
        }
        guard acquired.state == "locked" else {
            logger.error("profile root not acquired: \(acquired.error ?? "?", privacy: .public); opened unmanaged")
            _ = migrate()
            return (nil, .unmanaged(identity.root))
        }
        // Every way out that does not open under the owner's plan opens unmanaged, as before the owner: the
        // re-encryption has run (or runs now) first, so no key change is a reason for Chromium to drop a row.
        var migrated = false
        func unmanaged(_ why: String) -> (CEFProfileOwner?, CEFProfileLaunch) {
            logger.error("profile root opened unmanaged: \(why, privacy: .public)")
            if !migrated { _ = migrate() }
            owner.close(counts: nil)  // releases the lock; nothing opened, so no stamp is written
            return (nil, .unmanaged(identity.root))
        }
        var plan = owner.plan(engine)
        var restored: [String] = []
        var kind = plan.object["kind"] as? String ?? "?"
        let first = kind
        if kind == "corrupt_recovering" {
            let recovered = owner.recover()
            if let error = recovered.error { return unmanaged("recovery: \(error)") }
            restored = recovered.object["restored"] as? [String] ?? []
            plan = Reply(object: recovered.object["plan"] as? [String: Any] ?? [:], state: recovered.state)
            kind = plan.object["kind"] as? String ?? "?"
            logger.notice("profile root recovered \(restored.count, privacy: .public) stores from a snapshot (\(String(describing: plan.object["reason"]), privacy: .public))")
        }
        switch kind {
        case "migrate":
            if let error = owner.beginMigration().error { return unmanaged("migration not begun: \(error)") }
            migrated = true
            if migrate(), owner.commit().error == nil {
                logger.notice("profile migration committed")
            } else {
                // The snapshot comes back byte for byte and the plan turns `refused`: no key encrypts this launch.
                let rolled = owner.rollback()
                logger.error("profile migration failed; rolled back to the snapshot: \(rolled.error ?? "ok", privacy: .public)")
            }
        case "open":
            // Values an older or newer build wrote under another known key since: moved as on every launch.
            migrated = true
            _ = migrate()
        case "refused", "downgrade_copy":
            // Refused: nothing moves under a key that changed. A copy: the original stays byte for byte.
            migrated = true
        default:
            return unmanaged("plan \(kind): \(plan.error ?? "unknown")")
        }
        let opened = owner.open()
        guard opened.error == nil, let path = opened.object["chromium_root"] as? String else {
            return unmanaged("open: \(opened.error ?? "?")")
        }
        let mode: CEFProfileLaunch.Mode = switch opened.object["mode"] as? String {
        case "refused": .refused
        case "downgrade_copy": .downgradeCopy
        default: .normal
        }
        logger.notice("profile root plan=\(first, privacy: .public) then=\(kind, privacy: .public) mode=\(mode.rawValue, privacy: .public)")
        return (owner, CEFProfileLaunch(mode: mode, chromiumRoot: URL(filePath: path, directoryHint: .isDirectory),
                                        plan: first, restored: restored))
    }

    /// Persistent cookie rows of each profile folder under `root` (`Profile-<uuid>`: rows of `Network/Cookies`, else
    /// `Cookies`), read only; nil when a store cannot be read now (Chromium holds it). Blocking: off the main thread.
    static func persistentCookieCounts(root: URL) -> [String: Int]? {
        guard let folders = try? FileManager.checked.contentsOfDirectory(atPath: root.path) else { return [:] }
        var counts: [String: Int] = [:]
        for folder in folders where folder.hasPrefix("Profile-") {
            let profile = root.appending(path: folder)
            guard let store = ["Network/Cookies", "Cookies"].map({ profile.appending(path: $0) })
                .first(where: { FileManager.checked.fileExists(atPath: $0.path) }) else { continue }
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_open_v2(store.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM cookies WHERE is_persistent = 1", -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { return nil }
            counts[folder] = Int(sqlite3_column_int64(statement, 0))
        }
        return counts
    }

    /// The app's verifier of the Safe Storage key in its own item: the first 16 bytes of
    /// HMAC-SHA256(constant) under the AES key Chromium derives for `keyTag`, hex. Never the key; a different
    /// password gives a different verifier. Empty without a password.
    static func keyCheck(password: Data?, keyTag: CEFSafeStorageKey) -> String {
        guard let password, !password.isEmpty else { return "" }
        var key = CEFKeyTagMigration.deriveKey(password, salt: keyTag.salt)
        defer { key.resetBytes(in: 0 ..< key.count) }
        guard !key.isEmpty else { return "" }
        let message = Data("cmux browser profile key check v1".utf8)
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.withUnsafeBytes { k in
            message.withUnsafeBytes { m in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), k.baseAddress, key.count, m.baseAddress, message.count, &mac)
            }
        }
        return mac.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// One reply of the owner: its JSON object, the state after the call, and the error it reported.
    /// The object is plain JSON (strings, numbers, arrays, dictionaries) Rust wrote, read once and never mutated
    /// in place.
    struct Reply: @unchecked Sendable {  // crash-allow: an immutable JSONSerialization tree, copied by value, never shared mutably
        var object: [String: Any]
        var state: String
        var error: String? { object["error"] as? String }
    }
}

/// A launch whose browser lost most of a profile's saved cookies against the last clean close, with no Clear Browsing
/// Data between (the owner's detector, `check_after_open`). Counts and versions only, never a site, a cookie or the
/// profile's folder.
nonisolated struct BrowserProfileCookieDrop: Hashable, Sendable {
    /// The event's name in crash reporting and the local log.
    static let eventName = "browser.profile.cookie_drop"

    var before: Int
    var after: Int
    var fromAppVersion: String
    var toAppVersion: String
    var fromChromiumMajor: Int
    var toChromiumMajor: Int
    var keyTagChanged: Bool

    /// As crash reporting's browser failure (`BrowserEngineFailure.Kind.profileCookieDrop`).
    var failure: BrowserEngineFailure {
        .profileCookieDrop(before: before, after: after,
                           detail: "app \(fromAppVersion) -> \(toAppVersion); chromium \(fromChromiumMajor) -> \(toChromiumMajor); key tag changed: \(keyTagChanged ? "yes" : "no")")
    }
}

extension BrowserProfileCookieDrop {
    init?(detector object: [String: Any]) {
        func int(_ key: String) -> Int? { (object[key] as? NSNumber)?.intValue }
        guard let before = int("before"), let after = int("after") else { return nil }
        self.init(before: before, after: after,
                  fromAppVersion: object["from_version"] as? String ?? "", toAppVersion: object["to_version"] as? String ?? "",
                  fromChromiumMajor: int("from_major") ?? 0, toChromiumMajor: int("to_major") ?? 0,
                  keyTagChanged: (object["key_tag_changed"] as? NSNumber)?.boolValue ?? false)
    }
}
