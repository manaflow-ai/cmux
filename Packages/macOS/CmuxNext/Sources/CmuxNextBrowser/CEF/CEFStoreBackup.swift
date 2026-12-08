import CmuxNextCompat
import Foundation
import os

/// Copies of each profile's encrypted stores (cookies, saved passwords, cards: the files of ``CEFKeyTagMigration/columns``),
/// taken before Chromium or a migration can change them: on the first launch of each new app version, and right before
/// ``CEFKeyTagMigration`` rewrites a value.
///
/// Chromium deletes a cookie it cannot decrypt when it loads a profile, so a build that reads another key than the last
/// one wrote loses every cookie at its first launch. It happened twice on Lawrence's NIGHTLY: the CEF 159 update of
/// 2026-12-06 (#75865) wrote "v11" and dropped every "v10" cookie, and the build after #76493 (2026-12-07) read "v10"
/// again and dropped every "v11" cookie of each profile it opened. Neither time was there a copy from before the launch:
/// the cookies that came back came from a copy taken by hand hours later. With this copy, a future key change costs a
/// restore, not the sign-ins.
///
/// The copies are APFS clones (no data is copied until a file changes), in `Chromium Backups` next to the Chromium
/// root (never in it: Chromium and ``CEFKeyTagMigration`` read the root's folders as profiles). The newest ``keep``
/// copies of each kind are kept: a key tag copy never pushes out a copy from before an update (a "v11" value that
/// never decrypts stays "v11", so a key tag copy can be taken on every launch). Each copy holds values encrypted with cmux's own Safe Storage key, like the stores themselves.
nonisolated enum CEFStoreBackup {
    /// How many copies of each kind (before an update, before a key tag move) are kept.
    static let keep = 3

    enum Outcome: Equatable, Sendable {
        /// No Chromium profile yet: nothing to copy.
        case freshProfile
        /// The last launch ran this version: no copy.
        case sameVersion
        /// A copy of `files` store files was taken.
        case copied(folder: String, files: Int)
        /// A copy could not be finished; the next launch tries again.
        case failed
    }

    /// The store files of a profile: each file of ``CEFKeyTagMigration/columns``.
    static let storeFiles: [String] = Array(Set(CEFKeyTagMigration.columns.map(\.file))).sorted()
    /// A database file and the files SQLite keeps beside it.
    private static let sidecars = ["", "-journal", "-wal"]

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.store-backup")

    /// The folder that holds the copies of `root`'s stores.
    static func folder(root: URL) -> URL {
        root.deletingLastPathComponent().appending(path: "Chromium Backups")
    }

    /// The label of the copy ``CEFKeyTagMigration`` takes before it rewrites values.
    static let keyTagLabel = "before-key-tag"

    /// The version the last launch ran, written only after its copy was finished.
    static func versionFile(root: URL) -> URL {
        folder(root: root).appending(path: "last-version")
    }

    /// On the first launch of `version` on `root`, copies every profile's stores before anything opens them.
    static func takeOnVersionChange(root: URL, version: String, now: Date = Date()) -> Outcome {
        let files = FileManager.checked
        let marker = versionFile(root: root)
        let last = files.contents(atPath: marker.path).flatMap { String(data: $0, encoding: .utf8) }
        guard files.fileExists(atPath: root.appending(path: "Local State").path) else { return .freshProfile }
        if last == version { return .sameVersion }
        guard let copy = take(root: root, label: "before-" + safeLabel(version), now: now) else { return .failed }
        do {
            try files.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return .failed
        }
        guard files.createFile(atPath: marker.path, contents: Data(version.utf8)) else { return .failed }
        logger.notice("store backup: \(copy.files, privacy: .public) files before \(version, privacy: .public)")
        return .copied(folder: copy.folder, files: copy.files)
    }

    /// Copies the store files of every profile in `root` (or only `databases`, when given) into a new folder named
    /// `<UTC time>-<label>`, then keeps the newest ``keep`` folders. The folder name and the number of files copied, or
    /// nil when a copy failed (the partial folder stays and counts toward ``keep``).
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
        var copied = 0
        do {
            for database in sources {
                let profile = database.deletingLastPathComponent().lastPathComponent
                for suffix in sidecars {
                    let source = database.deletingLastPathComponent().appending(path: database.lastPathComponent + suffix)
                    guard files.fileExists(atPath: source.path) else { continue }
                    let destination = target.appending(path: profile)
                    try files.createDirectory(at: destination, withIntermediateDirectories: true)
                    // copyItem clones on APFS: no data is copied until either file changes.
                    try files.copyItem(at: source, to: destination.appending(path: source.lastPathComponent))
                    copied += 1
                }
            }
        } catch {
            logger.error("store backup: \(name, privacy: .public) not finished")
            return nil
        }
        prune(parent: parent, keyTag: label == keyTagLabel)
        return (name, copied)
    }

    /// Removes all but the newest ``keep`` copies of one kind. Only folders this type names (`<UTC time>-…`) are removed.
    private static func prune(parent: URL, keyTag: Bool) {
        let files = FileManager.checked
        guard let names = try? files.contentsOfDirectory(atPath: parent.path) else { return }
        let copies = names.filter { isCopyName($0) && $0.hasSuffix("-" + keyTagLabel) == keyTag }.sorted()
        for name in copies.dropLast(keep) {
            try? files.removeItem(at: parent.appending(path: name))
        }
    }

    /// `20261207T190403Z`: sorts by time as text.
    static func timestamp(_ date: Date) -> String {
        date.formatted(stampStyle)
    }

    private static let stampStyle = Date.ISO8601FormatStyle(dateSeparator: .omitted, dateTimeSeparator: .standard,
                                                            timeSeparator: .omitted, timeZone: .gmt)

    /// This app's build number (`CFBundleVersion`): a new one is a new version.
    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "" }

    private static func isCopyName(_ name: String) -> Bool {
        let stamp = name.prefix(16)
        guard stamp.count == 16, name.dropFirst(16).first == "-" else { return false }
        return stamp.enumerated().allSatisfy { index, character in
            switch index {
            case 8: character == "T"
            case 15: character == "Z"
            default: character.isASCII && character.isNumber
            }
        }
    }

    private static func safeLabel(_ text: String) -> String {
        String(text.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") ? $0 : "_" })
    }
}
