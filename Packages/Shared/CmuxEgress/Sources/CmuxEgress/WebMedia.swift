public import Foundation

/// The one rule for web video and audio a chat names: which links are media, which load with no
/// click, where such a load may go, how much it may fetch, and what its bytes must be. The agent
/// pane (React, through its Swift host's `AgentPaneSafeFetch`) and the Chief pane (MessagesLabHome's
/// `HomeWebVideos`) both follow it; `schemas/web-media/policy.json` writes it down once, and a test on
/// each side (CmuxEgressTests' `WebMediaPolicyTests`, webviews' `web-media-policy.test.ts`) fails
/// when either side differs from that file.
///
/// No click: only a source that tells no one but GitHub that a chat was read. A PR's clip on
/// raw.githubusercontent.com (our `pr-media` branch) gives a repository's owner no count or log of
/// who fetched it; a GitHub user attachment (`github.com/user-attachments/assets/<id>`) redirects to
/// GitHub's asset store with a signed, five-minute address, and one of a private repository needs a
/// GitHub session this fetch never sends, so it fails and waits for a click. The rest of github.com
/// stays behind the click: a release asset's download count shows its owner each fetch. Any other
/// site gets the click row and no request until the click: a fetch tells a site the chat was read and
/// from which address. Lawrence, 2026-12-04: "can we handle videos better".
public struct WebMedia {
    public init() {}
    public enum Kind: String, Sendable { case video, audio }

    /// The extensions a link to a video file ends in (its path, case-insensitive).
    public static let videoExtensions: [String] = ["mp4", "m4v", "mov", "webm"]
    /// The extensions a link to an audio file ends in.
    public static let audioExtensions: [String] = ["mp3", "m4a", "aac", "wav", "flac"]

    /// The prefixes of the sources that load with no click (the agent pane's page gets these from
    /// `link.inspect`'s policy); ``clickFreeHops(_:)`` is the exact test.
    public static let clickFreeSources: [String] = ["https://raw.githubusercontent.com/", "https://github.com/user-attachments/assets/"]
    /// Where a click-free raw file's load may go: the first request and every redirect.
    public static let rawHops: Set<String> = ["raw.githubusercontent.com"]
    /// Where a click-free user attachment's load may go: github.com, then GitHub's asset store.
    public static let attachmentHops: Set<String> = [
        "github.com", "github-production-user-asset-6210df.s3.amazonaws.com",
        "objects.githubusercontent.com", "private-user-images.githubusercontent.com",
    ]

    /// A load with no click fetches at most this much, within ``autoTimeoutSeconds``: a PR clip is a
    /// few megabytes, and a larger file waits for the click, which fetches up to ``maximumBytes``.
    public static let autoMaximumBytes = 32 << 20
    public static let autoTimeoutSeconds = 30
    /// A load after the person's click fetches at most this much, within ``timeoutSeconds``.
    public static let maximumBytes = 200 << 20
    public static let timeoutSeconds = 120

    /// `src` as a web address media may be fetched from: https, a host, no user name or password.
    public static func webURL(_ src: String) -> URL? {
        guard let url = URL(string: src), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        return url
    }

    /// Whether `url` is a GitHub user attachment, exactly `https://github.com/user-attachments/assets/<id>`
    /// (no query or fragment that could make github.com serve another path).
    public static func isAttachment(_ url: URL) -> Bool {
        listed(url, in: ["github.com"]) && url.query == nil && url.fragment == nil
            && url.path(percentEncoded: true).wholeMatch(of: /\/user-attachments\/assets\/[A-Za-z0-9-]{8,64}/) != nil
    }

    /// What web media `src` names: a video or audio file by its path's extension, a GitHub user
    /// attachment as video (its bytes decide: a picture there plays nothing); nil for anything else.
    public static func kind(of src: String) -> Kind? {
        guard let url = webURL(src) else { return nil }
        if isAttachment(url) { return .video }
        let ext = (url.path(percentEncoded: false) as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        return nil
    }

    /// The hosts a click-free load of `src` may reach (its first request and each redirect); nil when
    /// `src` is no web media (``kind(of:)``) or does not load without a click. It must be written exactly as a ``clickFreeSources`` prefix
    /// (lowercase, no port, user info, backslash or space before the path, so a page's WHATWG parse
    /// and this one agree) and parse to that host.
    public static func clickFreeHops(_ src: String) -> Set<String>? {
        // Only web media: a click-free load of anything else would fetch for nothing.
        guard kind(of: src) != nil, let url = URL(string: src) else { return nil }
        let raw = "https://raw.githubusercontent.com/"
        if src.hasPrefix(raw), src.count > raw.count { return listed(url, in: rawHops) ? rawHops : nil }
        if src.wholeMatch(of: /https:\/\/github\.com\/user-attachments\/assets\/[A-Za-z0-9-]{8,64}/) != nil, isAttachment(url) {
            return attachmentHops
        }
        return nil
    }

    /// Whether `url` is https with no user info, on the default port, at exactly one of `hosts`.
    public static func listed(_ url: URL, in hosts: Set<String>) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        return hosts.contains(host)
    }

    // MARK: A video file on this Mac

    // Lawrence, 2026-12-05, of the Chief pane's web videos: "like if the agent sends me a video". A video file an
    // agent names on this Mac (a recording it just made, a path, a `file://` link, a Markdown link or picture to it)
    // plays inline with no click in every chat pane: a local file is the person's own, so no site learns anything.
    // `schemas/web-media/policy.json` `local` writes this rule down. The Chief pane (HomeWebVideos) decides by
    // ``localVideo(_:home:roots:)``; the agent pane's host (AgentPaneReplyPaths, which also reads the chat's own folders
    // and relative paths) takes ``localVideoExtensions``, ``deniedFolders`` and ``isDeniedName(_:)`` from here; the
    // page's deny list (paths.ts) is tested against the file.

    /// The movies AVFoundation reads, which a local video must be (WebM plays only from the web, in the page).
    public static let localVideoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Folders under the home folder that hold credentials: nothing in one is ever shown or read for a reply.
    public static let deniedFolders = [".ssh", ".gnupg", "Library/Keychains", ".aws", ".config/gh"]

    /// Whether a file named `name` is a secret (a key, a certificate, an environment file), wherever it is.
    public static func isDeniedName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".pem") || lower.hasSuffix(".key") || lower.hasPrefix(".env")
    }

    /// The absolute path a local source names, by its spelling alone (the disk is never read): `/path`, `~/path` from
    /// `home`, or a `file://` URL with no host or `localhost`, decoded; `..` and `.` removed. Nil for a web address,
    /// another scheme, a relative path (only a chat with a folder reads one) or a path with a NUL.
    public static func localPath(_ src: String, home: String) -> String? {
        guard !src.isEmpty, src.utf8.count <= 4096, !src.utf8.contains(0) else { return nil }
        var path: String
        if src.lowercased().hasPrefix("file://") {
            guard let url = URL(string: src), url.isFileURL,
                  (url.host(percentEncoded: false) ?? "").isEmpty || url.host(percentEncoded: false) == "localhost" else { return nil }
            path = url.path(percentEncoded: false)
        } else if src.hasPrefix("/") {
            path = src
        } else if src == "~" || src.hasPrefix("~/") {
            path = home + src.dropFirst()
        } else {
            return nil
        }
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL.path(percentEncoded: false)
    }

    /// Whether the absolute `path` is a secret's name or inside one of ``deniedFolders`` of `home`.
    public static func isDenied(_ path: String, home: String) -> Bool {
        if isDeniedName((path as NSString).lastPathComponent) { return true }
        return deniedFolders.contains { isInside(path, root: home + "/" + $0) }
    }

    /// Whether `path` is `root` or inside it, by whole path components.
    public static func isInside(_ path: String, root: String) -> Bool {
        let root = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
        return path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    /// The absolute path of the local video `src` names when it plays with no click: a movie (``localVideoExtensions``)
    /// inside one of `roots` (the home folder, /tmp, the chat's folders) and not denied (``isDenied(_:home:)``). By
    /// spelling only: a caller that reads the file checks its real path (symlinks resolved) with this rule again.
    public static func localVideo(_ src: String, home: String, roots: [String]) -> String? {
        guard let path = localPath(src, home: home),
              localVideoExtensions.contains((path as NSString).pathExtension.lowercased()),
              !isDenied(path, home: home),
              roots.contains(where: { $0 != "/" && isInside(path, root: $0) }) else { return nil }
        return path
    }

    /// The container `data` begins with, by its first bytes (never the server's word or the name):
    /// mp4, mov, m4a, webm, mp3, wav or flac; nil for anything else, which is never played.
    public static func container(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        func ascii(_ range: Range<Int>) -> String? {
            bytes.count >= range.upperBound ? String(bytes: bytes[range], encoding: .ascii) : nil
        }
        if ascii(4 ..< 8) == "ftyp", let brand = ascii(8 ..< 12) {
            switch brand {
            case "qt  ": return "mov"
            case "M4A ", "M4B ": return "m4a"
            default: return "mp4"
            }
        }
        if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "webm" }
        if ascii(0 ..< 3) == "ID3" || (bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] & 0xE0 == 0xE0) { return "mp3" }
        if ascii(0 ..< 4) == "RIFF", ascii(8 ..< 12) == "WAVE" { return "wav" }
        if ascii(0 ..< 4) == "fLaC" { return "flac" }
        return nil
    }
}
