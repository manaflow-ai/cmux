import CmuxNextCompat
import CryptoKit
public import Foundation

/// Per-installation SSH link state: the cmux-tui client identity and
/// known-daemon records (owner-only), the download cache, and short link
/// socket paths. Namespaced by bundle id like Cloud's state.
public struct SSHPaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// `ssh-next` in the bundle's own folder under `cmux-next` (``NextSupport/bundleFolder(bundleID:)``);
    /// builds before kept it in classic cmux's `cmux/<bundle id>`, and the app moves it at launch.
    public static func standard(bundleID: String?) -> SSHPaths {
        SSHPaths(root: NextSupport().bundleFolder(bundleID: bundleID).appendingPathComponent("ssh-next", isDirectory: true))
    }

    public var clientState: URL { root.appendingPathComponent("link-state", isDirectory: true) }
    public var downloads: URL { root.appendingPathComponent("downloads", isDirectory: true) }

    /// Builds of one artifact the download cache keeps: the one in use and the last two used.
    public static let downloadsKept = 3

    /// Marks `file` (a download-cache build, `<artifact>-<commit12>`) used now and removes the
    /// same artifact's other builds past the `kept` most recently used, and their `.partial`
    /// fetches older than a day. Each build is ~97 MB and every nightly or DEV build fetches its
    /// own, so the never-pruned cache grew ~1.9 GB a day (11.9 GB, 198 builds on one Mac).
    public func pruneDownloads(using file: URL, kept: Int = SSHPaths.downloadsKept, now: Date = Date()) {
        let fm = FileManager.checked
        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        let name = file.lastPathComponent
        guard let dash = name.lastIndex(of: "-"), Self.isCommitPrefix(name[name.index(after: dash)...]) else { return }
        let artifact = name[...dash]
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let entries = try? fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: keys) else { return }
        var builds: [(url: URL, used: Date)] = []
        for entry in entries where entry.lastPathComponent != name && entry.lastPathComponent.hasPrefix(artifact) {
            let rest = entry.lastPathComponent.dropFirst(artifact.count)
            let used = (try? entry.blockingResourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            if rest.hasSuffix(".partial"), Self.isCommitPrefix(rest.dropLast(".partial".count)) {
                if now.timeIntervalSince(used) > 86_400 { try? fm.removeItem(at: entry) }
            } else if Self.isCommitPrefix(rest) {
                builds.append((entry, used))
            }
        }
        for stale in builds.sorted(by: { $0.used > $1.used }).dropFirst(max(kept - 1, 0)) {
            try? fm.removeItem(at: stale.url)
        }
    }

    private static func isCommitPrefix(_ text: Substring) -> Bool {
        RemoteUTF8Scanner.shared.isHexCommitPrefix(text)
    }

    /// The link's local v12 socket, short enough for `sun_path`.
    public func linkSocket(machineID: String) -> String {
        // Hashed by its name from before the move to `cmux-next`, so a link an older launch started keeps its socket.
        let fmt = RemoteFormattingScanner.shared
        var hasher = SHA256()
        fmt.hashUTF8(NextSupport.pathIdentity(root.path), into: &hasher)
        fmt.hashUTF8(machineID, into: &hasher)
        let hash = HexEncoding.lowercase(hasher.finalize().prefix(6))
        return fmt.appendPathComponent(NSTemporaryDirectory(), "cmux-ssh-\(hash).sock")
    }

    public func prepare() throws {
        for directory in [root, clientState, downloads] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}
