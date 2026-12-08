import CmuxNextCompat
import Foundation
import os

/// Copies of each profile's encrypted stores (cookies, saved passwords, cards: the files of ``CEFKeyTagMigration/columns``),
/// taken before Chromium or a migration can change them: on the first launch of each new app version, and right before
/// ``CEFKeyTagMigration`` rewrites a value. Builds on the mock keychain or with memory-only stores take none (their
/// keychain step does not run).
///
/// Chromium deletes a cookie it cannot decrypt when it loads a profile, so a build that reads another key than the last
/// one wrote loses every cookie at its first launch. It happened twice on Lawrence's NIGHTLY: the CEF 159 update of
/// 2026-12-06 (#75865) wrote "v11" and dropped every "v10" cookie, and the build after #76493 (2026-12-07) read "v10"
/// again and dropped every "v11" cookie of each profile it opened. Neither time was there a copy from before the launch:
/// the cookies that came back came from a copy taken by hand hours later. With this copy, a future key change costs a
/// restore, not the sign-ins.
///
/// The copies are APFS clones (no data is copied until a file changes), in `Chromium Backups` next to the Chromium
/// root (never in it: Chromium and ``CEFKeyTagMigration`` read the root's folders as profiles), readable only by this
/// user (0700). Each holds values encrypted with cmux's own Safe Storage key, like the stores themselves. A copy stays
/// while it is younger than ``keepAge`` (at most ``keepAtMost`` of each kind), so a loss noticed days and several
/// nightlies later still has a copy from before it; the newest ``keep`` copies taken before an update stay longer. A
/// key tag copy goes after ``keepAge``: a "v11" value that never decrypts stays "v11", so one can be taken on every
/// launch. The person's own deletes reach the copies: Clear Browsing Data's cookies remove that profile's cookie
/// copies (``forgetCookies(profileDirectory:root:)``), and a deleted profile's folders go from every copy
/// (`BrowserProfileStorageCleanup`).
nonisolated enum CEFStoreBackup {
    /// Copies taken before an update that stay at any age.
    static let keep = 3
    /// A copy younger than this stays (up to ``keepAtMost`` of its kind).
    static let keepAge: TimeInterval = 14 * 24 * 3600
    /// The most copies of one kind.
    static let keepAtMost = 20

    enum Outcome: Equatable, Sendable {
        /// No Chromium store yet: nothing to copy.
        case freshProfile
        /// The last launch ran this version: no copy.
        case sameVersion
        /// A copy of `files` store files was taken.
        case copied(folder: String, files: Int)
        /// A copy could not be finished (its folder was removed); the next launch tries again.
        case failed
    }

    /// The store files of a profile: each file of ``CEFKeyTagMigration/columns``.
    static let storeFiles: [String] = Array(Set(CEFKeyTagMigration.columns.map(\.file))).sorted()
    /// A database file and the files SQLite keeps beside it.
    static let sidecars = ["", "-journal", "-wal"]
    /// The label of the copy ``CEFKeyTagMigration`` takes before it rewrites values.
    static let keyTagLabel = "before-key-tag"

    private static var privateFolder: [FileAttributeKey: Any] { [.posixPermissions: 0o700] }
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.store-backup")

    /// The folder that holds the copies of `root`'s stores.
    static func folder(root: URL) -> URL {
        root.deletingLastPathComponent().appending(path: BrowserProfileStorageCleanup.backupFolderName)
    }

    /// The version the last launch ran, written only after its copy was finished.
    static func versionFile(root: URL) -> URL {
        folder(root: root).appending(path: "last-version")
    }

    /// This app's build number (`CFBundleVersion`): a new one is a new version.
    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "" }

    /// On the first launch of `version` on `root`, copies every profile's stores before anything opens them.
    static func takeOnVersionChange(root: URL, version: String, now: Date = Date()) -> Outcome {
        let files = FileManager.checked
        let marker = versionFile(root: root)
        guard files.fileExists(atPath: root.appending(path: "Local State").path) else { return .freshProfile }
        let last = files.contents(atPath: marker.path).flatMap { String(data: $0, encoding: .utf8) }
        if last == version { return .sameVersion }
        guard let copy = take(root: root, label: "before-" + safeLabel(version), now: now) else { return .failed }
        do {
            try files.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true,
                                      attributes: privateFolder)
        } catch {
            return .failed
        }
        guard files.createFile(atPath: marker.path, contents: Data(version.utf8)) else { return .failed }
        guard copy.files > 0 else { return .freshProfile }
        logger.notice("store backup: \(copy.files, privacy: .public) files before \(version, privacy: .public)")
        return .copied(folder: copy.folder, files: copy.files)
    }

    /// Copies the store files of every profile in `root` (or only `databases`, when given) into a new folder named
    /// `<UTC time>-<label>`, then removes the copies past their keep (``prune(parent:now:)``). The folder name and the
    /// number of files copied (0: no folder made), or nil when a copy failed; a failed copy's folder is removed.
    @discardableResult
    static func take(root: URL, label: String, databases: [URL]? = nil, now: Date = Date()) -> (folder: String, files: Int)? {
        let files = FileManager.checked
        let sources: [URL]
        if let databases {
            sources = databases
        } else {
            guard let profiles = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
                return nil
            }
            sources = profiles
                .filter { (try? $0.blockingResourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .flatMap { profile in storeFiles.map { profile.appending(path: $0) } }
        }
        let parent = folder(root: root)
        let name = timestamp(now) + "-" + label
        let target = parent.appending(path: name)
        defer { prune(parent: parent, now: now) }
        var copied = 0
        do {
            for database in sources {
                let profile = database.deletingLastPathComponent().lastPathComponent
                for suffix in sidecars {
                    let source = database.deletingLastPathComponent().appending(path: database.lastPathComponent + suffix)
                    guard files.fileExists(atPath: source.path) else { continue }
                    let destination = target.appending(path: profile)
                    try files.createDirectory(at: parent, withIntermediateDirectories: true, attributes: privateFolder)
                    try files.createDirectory(at: destination, withIntermediateDirectories: true, attributes: privateFolder)
                    // copyItem clones on APFS: no data is copied until either file changes.
                    try files.copyItem(at: source, to: destination.appending(path: source.lastPathComponent))
                    copied += 1
                }
            }
        } catch {
            try? files.removeItem(at: target)
            logger.error("store backup: \(name, privacy: .public) not finished")
            return nil
        }
        return (name, copied)
    }

    /// Removes the cookie files of `profileDirectory` (a `Profile-…` folder name) from every copy: Clear Browsing
    /// Data's cookies, so a cleared cookie does not live on in a copy.
    static func forgetCookies(profileDirectory: String, root: URL) {
        let files = FileManager.checked
        let parent = folder(root: root)
        guard let names = try? files.contentsOfDirectory(atPath: parent.path) else { return }
        for name in names where stampDate(name) != nil {
            let profile = parent.appending(path: name).appending(path: profileDirectory)
            for suffix in sidecars {
                try? files.removeItem(at: profile.appending(path: "Cookies" + suffix))
            }
        }
    }

    /// Keeps, of each kind, the copies younger than ``keepAge`` (at most ``keepAtMost``), and of the copies taken before
    /// an update also the newest ``keep``. Only folders this type names (`<UTC time>-…`) are removed.
    private static func prune(parent: URL, now: Date) {
        let files = FileManager.checked
        guard let names = try? files.contentsOfDirectory(atPath: parent.path) else { return }
        let copies = names.compactMap { name in stampDate(name).map { (name: name, date: $0) } }
        for keyTag in [false, true] {
            let kind = copies.filter { $0.name.hasSuffix("-" + keyTagLabel) == keyTag }.sorted { $0.name > $1.name }
            for (index, copy) in kind.enumerated() {
                let young = now.timeIntervalSince(copy.date) < keepAge && index < keepAtMost
                let newest = !keyTag && index < keep
                if !young && !newest { try? files.removeItem(at: parent.appending(path: copy.name)) }
            }
        }
    }

    /// `20261207T190403.123Z`: sorts by time as text; milliseconds keep two copies of one second apart.
    static func timestamp(_ date: Date) -> String {
        date.formatted(stampStyle)
    }

    private static let stampStyle = Date.ISO8601FormatStyle(dateSeparator: .omitted, dateTimeSeparator: .standard,
                                                            timeSeparator: .omitted, includingFractionalSeconds: true,
                                                            timeZone: .gmt)

    /// The time in a copy's folder name, or nil for a folder this type did not name.
    static func stampDate(_ name: String) -> Date? {
        guard let end = name.firstIndex(of: "Z"), name[name.index(after: end)...].first == "-" else { return nil }
        return try? stampStyle.parse(String(name[...end]))
    }

    private static func safeLabel(_ text: String) -> String {
        String(text.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") ? $0 : "_" })
    }
}
