import CmuxNextCompat
import CryptoKit
import Darwin
public import Foundation

/// Seals what a kept bundle's full signature check covered.
///
/// A rollback trusts the recorded team while this digest matches. Every item contributes its path,
/// type, mode and inode. Files and symlinks also contribute size and ctime, and symlinks their target.
/// Adding, removing or renaming a file changes the path list. A write, replacement or chmod changes
/// the file's ctime or inode. Replacing a directory changes its inode, and chmod changes its mode.
/// Directory size reflects its entries, already covered by the path list. Directory ctime adds
/// noise from timestamps and xattrs macOS writes, including on the bundle root.
///
/// Review of cmux#41013: a fingerprint of only the signature files and the executable let a changed
/// resource (bundled JavaScript) through a check that skipped resources.
nonisolated public struct KeptSeal: Codable, Equatable, Sendable {
    /// The walk ``init(bundle:)`` takes now. Directories count by path, mode and inode only.
    static let currentVersion = 2
    /// Nil for seals that included directory size and ctime.
    var version: Int?
    /// SHA-256 of the walk, hex.
    public var digest: String
    /// How many items it covered (a quick, readable sanity check in `kept.json`).
    public var items: Int

    /// The seal of `bundle` now; nil when it cannot be read.
    public init?(bundle: URL) {
        let root = bundle.path
        // Every item by its path relative to the bundle, walked by name with lstat (a symlink is an
        // item, never followed), so nothing depends on how the bundle's own path resolves.
        var paths: [String] = [""]
        var folders: [String] = [""]
        while let folder = folders.popLast() {
            let full = folder.isEmpty ? root : root + "/" + folder
            guard let names = try? FileManager.checked.contentsOfDirectory(atPath: full) else { return nil }
            for name in names {
                let path = folder.isEmpty ? name : folder + "/" + name
                var info = stat()
                guard lstat(root + "/" + path, &info) == 0 else { return nil }
                paths.append(path)
                if info.st_mode & S_IFMT == S_IFDIR { folders.append(path) }
            }
        }
        paths.sort()
        var hash = SHA256()
        for path in paths {
            let full = path.isEmpty ? root : root + "/" + path
            var info = stat()
            guard lstat(full, &info) == 0 else { return nil }
            let type = info.st_mode & S_IFMT
            var line: String
            if type == S_IFDIR {
                line = "\(path)\u{0}\(info.st_mode)\u{0}\(info.st_ino)"
            } else {
                line = "\(path)\u{0}\(info.st_mode)\u{0}\(info.st_size)\u{0}\(info.st_ino)\u{0}"
                    + "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
            }
            if type == S_IFLNK {
                line += "\u{0}" + ((try? FileManager.checked.destinationOfSymbolicLink(atPath: full)) ?? "?")
            }
            hash.update(data: Data((line + "\n").utf8))
        }
        digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        items = paths.count
        version = Self.currentVersion
    }

    /// The team `fullCheck` finds for `bundle`, with the seal taken around it: both nil when the
    /// check fails, or when the bundle changed while it ran (the seals before and after differ).
    static func verified(_ bundle: URL, fullCheck: (URL) -> String?) -> (team: String, seal: KeptSeal)? {
        guard let before = KeptSeal(bundle: bundle), let team = fullCheck(bundle),
              let after = KeptSeal(bundle: bundle), before == after else { return nil }
        return (team, after)
    }
}
