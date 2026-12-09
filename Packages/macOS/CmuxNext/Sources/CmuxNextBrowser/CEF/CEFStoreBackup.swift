import CmuxNextCompat
import Foundation
import os

/// A copy of each profile's encrypted stores (cookies, saved passwords, cards), taken on the first launch of each new
/// app version, before Chromium starts.
///
/// Chromium deletes a cookie it cannot decrypt when it loads a profile, so a build that reads another Safe Storage key
/// than the last one wrote loses every cookie at its first launch. It happened at two NIGHTLY updates in a row
/// (2026-12-06 and 2026-12-07: the CEF 159 key "v11", then "v10" again after #76493), and neither time was there a copy
/// from before the launch. With this copy, a future key change costs a restore, not the sign-ins.
///
/// The copies are APFS clones in `Chromium Backups` beside the Chromium root (never in it: Chromium reads the root's
/// folders as profiles), 0700, still encrypted with cmux's own key. A copy stays while younger than ``keepAge`` (at most
/// ``keepAtMost``), so a loss noticed days and several nightlies later still has its copy; the newest ``keep`` stay
/// longer. Clear Browsing Data's cookies reach the copies (``forgetCookies(profileDirectory:root:)``), and so does a
/// profile delete (`BrowserProfileStorageCleanup`). Builds on the mock keychain take none.
nonisolated enum CEFStoreBackup {
    static let keep = 3
    static let keepAge: TimeInterval = 14 * 24 * 3600
    static let keepAtMost = 20

    enum Outcome: Equatable, Sendable {
        case freshProfile, sameVersion, failed
        case copied(folder: String, files: Int)
    }

    /// The profile files that hold values encrypted with the Safe Storage key.
    static let storeFiles = ["Account Web Data", "Cookies", "Extension Cookies", "Login Data", "Login Data For Account",
                             "Safe Browsing Cookies", "Web Data"]
    /// A database file and the files SQLite keeps beside it.
    static let sidecars = ["", "-journal", "-wal"]

    private static var privateFolder: [FileAttributeKey: Any] { [.posixPermissions: 0o700] }
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.store-backup")

    static func folder(root: URL) -> URL {
        root.deletingLastPathComponent().appending(path: BrowserProfileStorageCleanup.backupFolderName)
    }

    /// This app's build number (`CFBundleVersion`): a new one is a new version.
    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "" }

    /// On the first launch of `version`, copies every profile's stores into `<UTC time>-before-<version>`. The version
    /// is recorded only after its copy finished; a failed copy leaves no folder of its own and is tried again next
    /// launch. Every launch removes the copies past their keep.
    static func takeOnVersionChange(root: URL, version: String, now: Date = Date()) -> Outcome {
        let files = FileManager.checked
        let parent = folder(root: root), marker = parent.appending(path: "last-version")
        guard files.fileExists(atPath: root.appending(path: "Local State").path) else { return .freshProfile }
        if files.contents(atPath: marker.path).flatMap({ String(data: $0, encoding: .utf8) }) == version {
            prune(parent: parent, now: now)
            return .sameVersion
        }
        guard let profiles = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return .failed
        }
        let label = String(version.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") ? $0 : "_" })
        let name = now.formatted(stampStyle) + "-before-" + label
        let target = parent.appending(path: name)
        defer { prune(parent: parent, now: now) }
        var copied = 0
        do {
            try files.createDirectory(at: parent, withIntermediateDirectories: true, attributes: privateFolder)
            // Not intermediate: a folder of the same name that is already there fails here and is never removed below.
            try files.createDirectory(at: target, withIntermediateDirectories: false, attributes: privateFolder)
        } catch {
            return .failed
        }
        do {
            for profile in profiles where (try? profile.blockingResourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                for source in storeFiles.flatMap({ file in sidecars.map { profile.appending(path: file + $0) } })
                    where files.fileExists(atPath: source.path) {
                    let destination = target.appending(path: profile.lastPathComponent)
                    try files.createDirectory(at: destination, withIntermediateDirectories: true, attributes: privateFolder)
                    // copyItem clones on APFS: no data is copied until either file changes.
                    try files.copyItem(at: source, to: destination.appending(path: source.lastPathComponent))
                    copied += 1
                }
            }
            guard files.createFile(atPath: marker.path, contents: Data(version.utf8)) else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? files.removeItem(at: target)
            logger.error("store backup: \(name, privacy: .public) not finished")
            return .failed
        }
        guard copied > 0 else {
            try? files.removeItem(at: target)
            return .freshProfile
        }
        logger.notice("store backup: \(copied, privacy: .public) files before \(version, privacy: .public)")
        return .copied(folder: name, files: copied)
    }

    /// Removes `profileDirectory`'s cookie files from every copy (Clear Browsing Data's cookies for all time; a shorter
    /// range keeps the copies, whose older cookies the live store keeps too).
    static func forgetCookies(profileDirectory: String, root: URL) {
        let files = FileManager.checked, parent = folder(root: root)
        for name in (try? files.contentsOfDirectory(atPath: parent.path)) ?? [] where stampDate(name) != nil {
            let profile = parent.appending(path: name).appending(path: profileDirectory)
            for suffix in sidecars { try? files.removeItem(at: profile.appending(path: "Cookies" + suffix)) }
        }
    }

    /// Keeps the copies younger than ``keepAge`` (at most ``keepAtMost``) and the newest ``keep``. Only folders this
    /// type names are removed.
    private static func prune(parent: URL, now: Date) {
        let files = FileManager.checked
        let names = ((try? files.contentsOfDirectory(atPath: parent.path)) ?? []).filter { stampDate($0) != nil }.sorted(by: >)
        for (index, name) in names.enumerated() where index >= keep {
            let young = index < keepAtMost && stampDate(name).map { now.timeIntervalSince($0) < keepAge } == true
            if !young { try? files.removeItem(at: parent.appending(path: name)) }
        }
    }

    /// `20261207T190403.123Z`: sorts by time as text; milliseconds keep two copies of one second apart.
    private static let stampStyle = Date.ISO8601FormatStyle(dateSeparator: .omitted, dateTimeSeparator: .standard,
                                                            timeSeparator: .omitted, includingFractionalSeconds: true,
                                                            timeZone: .gmt)

    /// The time in a copy's folder name, or nil for a folder this type did not name.
    static func stampDate(_ name: String) -> Date? {
        guard let end = name.firstIndex(of: "Z"), name[name.index(after: end)...].first == "-" else { return nil }
        return try? stampStyle.parse(String(name[...end]))
    }
}

nonisolated extension CEFKeychainMigration {
    /// The keychain step before `CefInitialize`: the store copy of a new version (``CEFStoreBackup``), then ``prepare``.
    static func prepareAfterStoreBackup(item: CEFKeychainItem, profileRoot: URL, keychain: any CEFKeychainAccess) -> Outcome {
        _ = CEFStoreBackup.takeOnVersionChange(root: profileRoot, version: CEFStoreBackup.appVersion)
        return prepare(item: item, profileRoot: profileRoot, keychain: keychain)
    }
}
