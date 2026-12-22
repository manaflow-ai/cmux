// SPDX-License-Identifier: GPL-3.0-or-later
import CmuxNextCompat
import CmuxNextWakeups
import CryptoKit
import Darwin
import Foundation
import os
import Security

/// Copies a signed helper app out of this app's bundle and returns the copy to launch
/// (``SignedHelperLaunch``; the Screen Sharing helper, plans/cmux-next/screen-sharing-helper.md).
///
/// macOS 26 checks Screen Recording for a helper that runs from inside an app bundle as the
/// outermost app, not as the helper. A copy outside any app is checked as itself.
///
/// The copy lives at ONE fixed path per helper bundle id,
/// `~/Library/Application Support/cmux-next/helper/<bundle id>/<bundle name>.app`, for every
/// build: macOS keeps a screen-capture approval per executable path (replayd's
/// `ScreenCaptureApprovals.plist`), so a new path per build asked the person again after every
/// update. The cmux-tui daemon and acpmux (Rust `cmux_signed_bundle::helper_folder`) stage the
/// same helper at the same path; every stager takes the folder's `.lock` (flock) first, and the
/// marker `.verified` holds the content digest Rust's stager checks. The copy is reused while it
/// matches the source (CFBundleVersion and code directory hash), and replaced atomically when the
/// source changes: copied to a private temporary folder, checked, then swapped in. A process of
/// the old copy keeps its open files. A copy that cannot be made or verified is never launched.
/// Paths are never followed through a symlink: the folders must be this user's own real
/// directories.
///
/// One identity per channel: every DEV build's helper is `com.cmuxterm.app.debug.screen-sharing`
/// (bundle-screen-sharing-helper.sh), and a NIGHTLY side build's carries NIGHTLY's, so the folder is
/// named by the source helper's own bundle id; a build other than the channel's own app (a side build,
/// a tagged DEV build) stages in its own folder inside it (``screenSharing(bundleID:helperBundleID:home:)``). Copies of the old per-app layout
/// (`cmux-next/screen-sharing/<16 hex>/`, one per build, never removed) and of per-tag DEV helper
/// ids are removed once they are an hour old, and a per-tag DEV id's privacy rows are reset
/// (`tccutil reset All <id>`), so System Settings keeps one row per channel.
nonisolated struct SignedHelperStaging: Sendable {
    /// What decides that a copy is the same helper as its source.
    struct Stamp: Equatable, Sendable {
        var version: String
        var codeDirectoryHash: Data
    }

    /// The file and signature work (the real ones by default, fakes in tests).
    struct Operations: Sendable {
        /// Copies the bundle at `source` to the new path `destination` without quarantine.
        var copy: @Sendable (_ source: URL, _ destination: URL) async -> Bool
        /// The bundle's version and code directory hash; nil when unsigned or unreadable.
        var stamp: @Sendable (URL) -> Stamp?
        /// Whether `copy` passes the signature check that `source` passed.
        var verify: @Sendable (_ copy: URL, _ source: URL) -> Bool
        /// Pre-warms macOS Gatekeeper silently on a freshly verified copy before swap, so spawning
        /// the helper does not pop CoreServicesUIAgent's "Verifying..." window and steal focus.
        var scan: @Sendable (URL) async -> Void = { _ in }
        /// Drops every privacy row of a helper bundle id no build uses any more (System Settings
        /// lists one row per id).
        var forget: @Sendable (_ bundleID: String) async -> Void = { _ in }

        /// Copies with ditto, checks a copy against its source's own designated requirement, and
        /// pre-warms Gatekeeper silently with gktool scan before swapping in.
        static let system = Operations(copy: { await SignedHelperStaging.ditto($0, $1) },
                                       stamp: { SignedHelperStaging.readStamp($0) },
                                       verify: { copy, source in SignedHelperStaging.satisfiesDesignatedRequirement(copy, of: source) },
                                       scan: { await SignedHelperStaging.prewarmGatekeeper($0) },
                                       forget: { await SignedHelperStaging.tccReset($0) })
    }

    /// Filesystem seams for rename races, path checks and cleanup.
    struct FileSystem: Sendable {
        struct Entry: Sendable {
            var owner: uid_t
            var mode: mode_t
            var modified: Date

            static func read(_ url: URL) -> Entry? {
                var info = stat()
                guard lstat(url.path, &info) == 0 else { return nil }
                return Entry(owner: info.st_uid, mode: info.st_mode,
                             modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                                            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000))
            }
        }

        var move: @Sendable (URL, URL, UInt32) -> Int32 = { source, destination, flags in
            renamex_np(source.path, destination.path, flags) == 0 ? 0 : errno
        }
        var now: @Sendable () -> Date = { Date() }
        var inspect: @Sendable (URL) -> Entry? = { Entry.read($0) }
        var resolve: @Sendable (URL) -> String? = { url in
            // Foundation rewrites /private aliases. Compare the POSIX real path.
            guard let path = realpath(url.path, nil) else { return nil }
            defer { free(path) }
            return String(cString: path)
        }
    }

    /// The private folder that holds the copy (one per helper bundle id, and per build for any but the channel's own app).
    let folder: URL
    let operations: Operations
    let home: URL
    let fileSystem: FileSystem
    /// The folder every copy of this kind lives under (`folder` must be inside it).
    let root: URL
    /// The folder builds before the fixed path kept this app's copy in, removed once (nil: none).
    /// Its siblings, the other builds' folders of that layout, go too (``removeOtherBuildsCopies``).
    let legacy: URL?

    init(folder: URL, home: URL, root: URL, legacy: URL? = nil, operations: Operations = .system, fileSystem: FileSystem = .init()) {
        self.folder = folder
        self.operations = operations
        self.home = home
        self.fileSystem = fileSystem
        self.root = root
        self.legacy = legacy
    }

    /// The name of the lock every stager of a folder flocks, and of the digest marker.
    static let lockName = ".lock"
    static let markerName = ".verified"
    /// How long a stager waits for another one's lock.
    static let lockBudget: TimeInterval = 120

    /// Every DEV build's helper bundle id, whatever its tag (bundle-screen-sharing-helper.sh).
    static let devHelperBundleID = "com.cmuxterm.app.debug.screen-sharing"

    /// The helper bundle id of the channel app `bundleID` belongs to: one for every DEV build
    /// (`com.cmuxterm.app.debug[.<tag>]`), else the app's id plus `.screen-sharing`.
    static func channelHelperBundleID(forApp bundleID: String) -> String {
        if bundleID == "com.cmuxterm.app.debug" || bundleID.hasPrefix("com.cmuxterm.app.debug.") { return devHelperBundleID }
        return "\(bundleID).screen-sharing"
    }

    /// A DEV helper id named per tag (`com.cmuxterm.app.debug.<tag>.screen-sharing`), from builds
    /// before the one DEV identity: no build makes one any more.
    static func isPerTagDevHelperBundleID(_ id: String) -> Bool {
        id != devHelperBundleID && id.hasPrefix("com.cmuxterm.app.debug.") && id.hasSuffix(".screen-sharing")
    }

    /// A bundle id safe to name a folder or pass to a tool: plain reverse-DNS, no slash, no dot-dot.
    static func isPlainBundleID(_ id: String) -> Bool {
        !id.isEmpty && !id.contains("..") && !id.hasPrefix(".") && !id.hasSuffix(".")
            && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 46 || $0 == 45 }
    }

    /// The Screen Sharing helper's copy (plans/cmux-next/screen-sharing-helper.md), checked against the source's own
    /// designated requirement: `<NextSupport>/helper/<helper id>/<its name>` for the channel's own app, any other build's in
    /// `<helper id>/<app id>/` (Rust's `cmux_signed_bundle::build_helper_folder`), so two builds never swap one copy.
    /// `helperBundleID` is the bundled helper's own id (a side build carries NIGHTLY's); without one, the channel's.
    /// The folder builds before kept it in, `cmux-next/screen-sharing/<scope>`, is removed, and so are other builds' ones.
    static func screenSharing(bundleID: String = Bundle.main.bundleIdentifier ?? "com.cmuxterm.app.next",
                              helperBundleID: String? = nil,
                              home: URL = FileManager.default.homeDirectoryForCurrentUser) -> SignedHelperStaging {
        let support = NextSupport(applicationSupport: home.appending(path: "Library/Application Support", directoryHint: .isDirectory))
        let root = support.folder.appending(path: "helper", directoryHint: .isDirectory)
        let legacy = support.folder.appending(path: "screen-sharing", directoryHint: .isDirectory)
            .appending(path: NextSupport.computerUseScope(bundleID), directoryHint: .isDirectory)
        let id = helperBundleID.flatMap { isPlainBundleID($0) ? $0 : nil } ?? channelHelperBundleID(forApp: bundleID)
        let shared = "\(bundleID).screen-sharing" == id || !isPlainBundleID(bundleID) || isLegacyScopeName(bundleID)
        return SignedHelperStaging(folder: root.appending(path: shared ? id : "\(id)/\(bundleID)", directoryHint: .isDirectory),
                                   home: home, root: root, legacy: legacy)
    }

    /// Where the copy of `source` goes.
    func destination(for source: URL) -> URL {
        folder.appending(path: source.lastPathComponent, directoryHint: .isDirectory)
    }

    /// The copy of `source` to launch: the existing one when it matches, else
    /// a fresh verified copy. Nil when the copy cannot be made or verified.
    @concurrent func stage(_ source: URL) async -> URL? {
        let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "signed-helper")
        guard trustedFolder(create: true, logger: logger) else {
            logger.error("helper copy: \(folder.path, privacy: .public) is not a private directory of this user")
            return nil
        }
        // The daemon's and acpmux's stagers take the same lock: one swap at a time.
        guard let lock = await lockFolder() else {
            logger.error("helper copy: cannot lock \(folder.path, privacy: .public)")
            return nil
        }
        defer {
            flock(lock, LOCK_UN)
            close(lock)
        }
        sweepStaleFolders()
        removeLegacyFolder(logger: logger)
        await removeOtherBuildsCopies(logger: logger)
        guard let wanted = operations.stamp(source) else {
            logger.error("helper copy: cannot read the signature of \(source.path, privacy: .public)")
            return nil
        }
        let destination = destination(for: source)
        let marker = folder.appending(path: Self.markerName, directoryHint: .notDirectory)
        if Self.isRealDirectory(destination.path), operations.stamp(destination) == wanted, operations.verify(destination, source) {
            if access(marker.path, F_OK) != 0 { writeMarker(for: destination, at: marker) }
            return destination
        }
        let staging = folder.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(staging.path, 0o700) == 0 else { return nil }
        defer { try? FileManager.checked.removeItem(at: staging) }
        let copy = staging.appending(path: source.lastPathComponent, directoryHint: .isDirectory)
        guard await operations.copy(source, copy) else {
            logger.error("helper copy: copying \(source.path, privacy: .public) failed")
            return nil
        }
        guard trustedFolder(create: false) else { return nil }
        _ = removexattr(copy.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard Self.isRealDirectory(copy.path), operations.stamp(copy) == wanted, operations.verify(copy, source) else {
            logger.error("helper copy: the copy of \(source.path, privacy: .public) did not pass its signature check")
            return nil
        }
        // Warm Gatekeeper silently before swapping in: same-volume rename keeps syspolicyd's
        // assessment cache hit so first spawn never pops "Verifying..." and steals focus.
        await operations.scan(copy)
        // Swap the new copy in, so a launch never sees a half-written helper;
        // the old copy then sits in the staging folder, which the defer removes.
        // Anything else in the way (a symlink, a file) is unlinked, never followed.
        // The marker goes first, so it never names a copy it was not written for.
        _ = unlink(marker.path)
        var existing = stat()
        var flags = RENAME_EXCL
        if lstat(destination.path, &existing) == 0 {
            if existing.st_mode & S_IFMT == S_IFDIR {
                flags = RENAME_SWAP
            } else {
                guard unlink(destination.path) == 0 else { return nil }
            }
        }
        let failure = fileSystem.move(copy, destination, UInt32(flags))
        guard failure == 0 else {
            if failure == EEXIST, trustedFolder(create: false), Self.isRealDirectory(destination.path),
               operations.stamp(destination) == wanted, operations.verify(destination, source) {
                return destination
            }
            logger.error("helper copy: cannot move the copy to \(destination.path, privacy: .public) (errno \(failure, privacy: .public))")
            return nil
        }
        guard trustedFolder(create: false), Self.isRealDirectory(destination.path) else { return nil }
        writeMarker(for: destination, at: marker)
        logger.notice("helper copied to \(destination.path, privacy: .public)")
        return destination
    }

    /// Opens the folder's `.lock` (never through a symlink) and takes its exclusive flock,
    /// waiting up to ``lockBudget`` for another stager; the descriptor, or nil.
    private func lockFolder() async -> Int32? {
        let path = folder.appending(path: Self.lockName, directoryHint: .notDirectory).path
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        let deadline = fileSystem.now().addingTimeInterval(Self.lockBudget)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, fileSystem.now() < deadline, !Task.isCancelled else {
                close(descriptor)
                return nil
            }
            // wakeup-allow: a bounded wait for another stager's flock; nothing signals its release.
            try? await Task.sleep(for: .milliseconds(50))
        }
        return descriptor
    }

    /// Writes the content digest Rust's stager checks (``contentDigest(_:)``) beside the copy, so
    /// the daemon reuses the app's copy instead of making it again. Best effort: without it
    /// the daemon only copies again.
    private func writeMarker(for copy: URL, at marker: URL) {
        guard let digest = Self.contentDigest(copy) else { return }
        try? Data(digest.utf8).blockingWrite(to: marker, options: [.atomic])
    }

    /// Lowercase hex SHA-256 over the executable, the seal and the Info.plist, in that order:
    /// Rust's `cmux_signed_bundle::digest_of` with `digest_parts`.
    static func contentDigest(_ bundle: URL) -> String? {
        let contents = bundle.appending(path: "Contents", directoryHint: .isDirectory)
        guard let plistData = try? Data(blockingContentsOf: contents.appending(path: "Info.plist")),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
              let executable = plist["CFBundleExecutable"] as? String, !executable.contains("/") else { return nil }
        var hasher = SHA256()
        for part in ["MacOS/\(executable)", "_CodeSignature/CodeResources", "Info.plist"] {
            guard let data = try? Data(blockingContentsOf: contents.appending(path: part)) else { return nil }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Removes the folder builds before the fixed path kept this app's copy in (``legacy``): its
    /// copies (`*.app`) and staging folders, this user's real directories only, then the folder
    /// and its parent once empty. Anything else in it stays, and so does the folder.
    private func removeLegacyFolder(logger: Logger) {
        guard let legacy, Self.isRealDirectory(legacy.path),
              let entries = try? FileManager.checked.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.pathExtension == "app" || entry.lastPathComponent.hasPrefix(".staging-") {
            guard Self.isRealDirectory(entry.path) else { continue }
            if (try? FileManager.checked.removeItem(at: entry)) != nil {
                logger.notice("helper copy: removed the old copy \(entry.path, privacy: .public)")
            }
        }
        // rmdir fails, and so keeps, a folder that still holds anything.
        if rmdir(legacy.path) == 0 {
            _ = rmdir(legacy.deletingLastPathComponent().path)
        }
    }

    /// Removes the copies other builds left: ``legacy``'s sibling `<16 hex>` folders (the old
    /// layout made one per build and never removed it) and per-tag DEV helper folders beside
    /// ``folder``. No build stages to either any more, so only a build from before this one writes
    /// there; a copy younger than ``otherBuildsGrace`` stays for it. A helper still running from a
    /// removed copy keeps its open files (as at a swap). Each per-tag DEV helper id it removed a
    /// copy of gets its privacy rows reset, so System Settings stops listing a row per build. Only
    /// `*.app` and `.staging-*` directories of this user are removed; a folder that holds anything
    /// else keeps it, and stays.
    private func removeOtherBuildsCopies(logger: Logger) async {
        var folders: [URL] = []
        if let legacy {
            let layout = legacy.deletingLastPathComponent()
            let names = (try? FileManager.checked.contentsOfDirectory(atPath: layout.path)) ?? []
            folders += names.sorted().filter(Self.isLegacyScopeName).map { layout.appending(path: $0, directoryHint: .isDirectory) }
        }
        let siblings = (try? FileManager.checked.contentsOfDirectory(atPath: root.path)) ?? []
        folders += siblings.sorted().filter { $0 != folder.lastPathComponent && Self.isPerTagDevHelperBundleID($0) }
            .map { root.appending(path: $0, directoryHint: .isDirectory) }
        let candidates = folders.filter { Self.isRealDirectory($0.path) }
        guard !candidates.isEmpty else { return }
        let cutoff = fileSystem.now().addingTimeInterval(-Self.otherBuildsGrace)
        var forgotten = Set<String>()
        for directory in candidates {
            guard let entries = try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { continue }
            for entry in entries where entry.pathExtension == "app" || entry.lastPathComponent.hasPrefix(".staging-") {
                guard Self.isRealDirectory(entry.path), let info = fileSystem.inspect(entry), info.modified < cutoff else { continue }
                // Reset first: tccutil resolves the id through Launch Services, which no longer
                // knows it once its last bundle is gone ("No such bundle identifier").
                if let id = Self.bundleIdentifier(entry), id != folder.lastPathComponent, Self.isPerTagDevHelperBundleID(id),
                   forgotten.insert(id).inserted {
                    await operations.forget(id)
                    logger.notice("helper copy: reset the privacy rows of \(id, privacy: .public)")
                }
                guard (try? FileManager.checked.removeItem(at: entry)) != nil else { continue }
                logger.notice("helper copy: removed another build's copy \(entry.path, privacy: .public)")
            }
            // rmdir fails, and so keeps, a folder that still holds anything (its lock, a note).
            for leftover in [".lock", ".verified"] {
                _ = unlink(directory.appending(path: leftover, directoryHint: .notDirectory).path)
            }
            _ = rmdir(directory.path)
        }
    }

    /// How old another build's copy must be before it is removed: an older build still running
    /// may have just made it.
    static let otherBuildsGrace: TimeInterval = 3600

    /// A folder name of the old per-app layout: ``NextSupport/computerUseScope(_:)``'s 16 hex.
    static func isLegacyScopeName(_ name: String) -> Bool {
        name.utf8.count == 16 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A bundle's CFBundleIdentifier, read from its Info.plist; nil when unreadable.
    static func bundleIdentifier(_ bundle: URL) -> String? {
        guard let data = try? Data(blockingContentsOf: bundle.appending(path: "Contents/Info.plist")),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return nil }
        return plist["CFBundleIdentifier"] as? String
    }

    /// Checks each parent before creating a child. Existing modes are never
    /// repaired: a folder with group write (umask 002 makes 0775) is refused
    /// too, since the group is `staff`, which holds every local user, so
    /// another user could swap the copy. `logger` names the folder that failed.
    private func trustedFolder(create: Bool, logger: Logger? = nil) -> Bool {
        let named = folder.absoluteURL
        let namedHome = home.absoluteURL
        guard !named.pathComponents.contains("."), !named.pathComponents.contains(".."),
              named.path.hasPrefix(root.absoluteURL.path + "/"), named.path.hasPrefix(namedHome.path + "/"),
              let real = fileSystem.resolve(namedHome), real == Self.withPrivatePrefix(namedHome.path) else {
            logger?.error("helper copy: home \(home.path, privacy: .public) is not its own real path (\(fileSystem.resolve(home.absoluteURL) ?? "missing", privacy: .public))")
            return false
        }
        // Checked under the real home: a /tmp HOME's folders are /private/tmp's.
        let home = URL(fileURLWithPath: real, isDirectory: true)
        let expected = URL(fileURLWithPath: real + named.path.dropFirst(namedHome.path.count), isDirectory: true)
        var directory = home
        for component in expected.pathComponents.dropFirst(home.pathComponents.count) {
            directory.append(path: component, directoryHint: .isDirectory)
            if create, mkdir(directory.path, 0o700) != 0, errno != EEXIST { return false }
            guard let info = fileSystem.inspect(directory), info.mode & S_IFMT == S_IFDIR,
                  info.owner == geteuid(), info.mode & 0o022 == 0 else {
                let found = fileSystem.inspect(directory).map { "owner \($0.owner), mode \(String($0.mode, radix: 8))" } ?? "missing"
                logger?.error("helper copy: \(directory.path, privacy: .public) must be a real directory of this user without group or world write (\(found, privacy: .public))")
                return false
            }
        }
        return fileSystem.resolve(expected) == expected.path
    }

    /// Removes only this user's real staging directories older than five minutes.
    private func sweepStaleFolders() {
        let cutoff = fileSystem.now().addingTimeInterval(-300)
        guard let entries = try? FileManager.checked.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(".staging-") {
            guard let info = fileSystem.inspect(entry), info.mode & S_IFMT == S_IFDIR,
                  info.owner == geteuid(), info.modified < cutoff else { continue }
            try? FileManager.checked.removeItem(at: entry)
        }
    }

    /// PATH with the `/private` Foundation drops put back: `/tmp`, `/var` and `/etc` are the system's
    /// root-owned links into `/private`, and a HOME under one reads back without it (a launch with
    /// HOME=/private/tmp/x answers /tmp/x from `homeDirectoryForCurrentUser`, so realpath never matched
    /// and every walk home's Screen Sharing helper was refused). Any other path is itself.
    static func withPrivatePrefix(_ path: String) -> String {
        for alias in ["/tmp", "/var", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
            return "/private" + path
        }
        return path
    }

    /// A directory owned by this user, not a symlink.
    static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
    }

    // MARK: The system operations

    /// `/usr/bin/tccutil reset All <bundleID>`: drops the id's privacy rows (no admin needed).
    static func tccReset(_ bundleID: String) async {
        guard isPlainBundleID(bundleID) else { return }
        let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/tccutil"), ["reset", "All", bundleID],
                                     environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(10))
        _ = try? await AsyncProcess().run(request)
    }

    /// `/usr/bin/gktool scan`: warms macOS Gatekeeper silently on a freshly copied helper bundle so
    /// first spawn does not show CoreServicesUIAgent's focus-stealing "Verifying..." dialog.
    static func prewarmGatekeeper(_ bundle: URL) async {
        let gktool = URL(fileURLWithPath: "/usr/bin/gktool")
        guard FileManager.checked.isExecutableFile(atPath: gktool.path) else { return }
        let request = ProcessRequest(gktool, ["scan", bundle.path],
                                     environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(30))
        _ = try? await AsyncProcess().run(request)
    }

    /// `/usr/bin/ditto --noqtn`: a bundle copy that keeps the signature and drops quarantine.
    static func ditto(_ source: URL, _ destination: URL) async -> Bool {
        let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/ditto"), ["--noqtn", source.path, destination.path],
                                     environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(60))
        guard let outcome = try? await AsyncProcess().run(request) else { return false }
        return outcome.succeeded
    }

    static func readStamp(_ bundle: URL) -> Stamp? {
        guard let data = try? Data(blockingContentsOf: bundle.appending(path: "Contents/Info.plist")),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let version = plist["CFBundleVersion"] as? String,
              let hash = cdhash(bundle) else { return nil }
        return Stamp(version: version, codeDirectoryHash: hash)
    }

    /// The cdhash of signed code on disk.
    static func cdhash(_ url: URL) -> Data? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoUnique as String] as? Data
    }

    private static func designatedRequirement(of source: URL) -> SecRequirement? {
        var sourceCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(source as CFURL, [], &sourceCode) == errSecSuccess, let sourceCode else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(sourceCode, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    /// Whether `copy` is validly signed (strict, all architectures, nested code)
    /// and satisfies the designated requirement of `source`.
    static func satisfiesDesignatedRequirement(_ copy: URL, of source: URL) -> Bool {
        guard let requirement = designatedRequirement(of: source) else { return false }
        var copyCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(copy as CFURL, [], &copyCode) == errSecSuccess, let copyCode else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        // concurrency-allow: only the verify operation calls it, and only the @concurrent stage(_:) runs that, never main
        return SecStaticCodeCheckValidity(copyCode, flags, requirement) == errSecSuccess
    }
}
