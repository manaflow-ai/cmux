#if canImport(CmuxConversationUI)
import AVFoundation
#endif
import CmuxConversationCore
#if canImport(CmuxConversationUI)
import CmuxConversationUI
#endif
import CmuxEgress
import CmuxMobileArtifacts
import CmuxStreamingVideo
import Foundation

/// A recording an agent names in a Chief message, played on the phone (Lawrence, 2026-12-05: "like if the agent
/// sends me a video"). On the Mac the Chief pane plays it in place (HomeWebVideos, by `WebMedia.localVideo`); here
/// a line that holds only the recording (a path, a `file://` link, `<path>`, a code span, a Markdown link or
/// picture) becomes the conversation's video bubble (`ConversationAttachment.Kind.video`): the first frame with a
/// play mark and the length, played full screen on a tap, as a video sent from the phone.
///
/// The phone reads the file over the paired link's `file-preview` service, which serves an approved phone what the
/// Mac app can read (SECURITY.md, T45; refused when the person turned Let iPhones Browse Folders off, and then the
/// line stays a link). What loads with no tap is this rule's, as the Mac's Chief pane: a movie by name, in /tmp or a
/// home folder, through no credentials folder and with no secret's name, at most ``maximumBytes``, and movie bytes.
enum ChiefLocalVideo {
    /// Where a Mac's recordings live by spelling: /tmp (and its real path) and the users' home folders; a path
    /// elsewhere is never read on its own.
    static let roots = ["/tmp", "/private/tmp", "/Users"]

    /// The most a recording may be to load without a tap (`WebMedia.autoMaximumBytes`, as the Mac's pane).
    static let maximumBytes = Int64(WebMedia.autoMaximumBytes)

    /// The absolute path of the recording `line` holds alone, or nil (a sentence, a web address, `~`, a relative
    /// path, not a movie, or a denied one).
    static func path(inLine line: String) -> String? {
        var source = line.trimmingCharacters(in: .whitespaces)
        var markdown = false
        // `[label](target)` or `![alt](target)`, alone on the line.
        if source.hasSuffix(")"), source.hasPrefix("[") || source.hasPrefix("!["),
           let split = source.range(of: "](") {
            let label = source[source.index(source.startIndex, offsetBy: source.hasPrefix("!") ? 2 : 1)..<split.lowerBound]
            guard !label.contains("]"), !label.contains("[") else { return nil }
            source = String(source[split.upperBound..<source.index(before: source.endIndex)]).trimmingCharacters(in: .whitespaces)
            markdown = true
        }
        if source.count >= 2, source.hasPrefix("<"), source.hasSuffix(">") {
            source = String(source.dropFirst().dropLast())
            guard !source.contains(where: { "<>".contains($0) }) else { return nil }
        } else if markdown, source.contains(where: { $0.isWhitespace || "()[]<>".contains($0) }) {
            // A Markdown target without `<>` holds no space or bracket: this is two links or a sentence.
            return nil
        } else if source.count >= 2, source.hasPrefix("`"), source.hasSuffix("`") {
            source = source.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        }
        if markdown, !source.lowercased().hasPrefix("file:") {
            source = source.removingPercentEncoding ?? source
        }
        // The phone does not know the Mac's home folder, so `~` is never guessed.
        guard !source.hasPrefix("~"), !source.contains("\n"),
              let path = WebMedia.localPath(source, home: "/nonexistent-home"),
              WebMedia.localVideoExtensions.contains((path as NSString).pathExtension.lowercased()),
              !WebMedia.isDeniedName((path as NSString).lastPathComponent),
              !throughDeniedFolder(path),
              roots.contains(where: { WebMedia.isInside(path, root: $0) && path != $0 }) else { return nil }
        return path
    }

    /// The recordings `text` names on lines of their own, each once, in order.
    static func paths(in text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let path = path(inLine: String(line)), seen.insert(path).inserted else { return nil }
            return path
        }
    }

    /// Whether a folder of the deny list (`WebMedia.deniedFolders`) is anywhere in `path`: the phone cannot tell
    /// the Mac's home, so it refuses the folder wherever it is, as the Mac does.
    static func throughDeniedFolder(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        return WebMedia.deniedFolders.contains { folder in
            let denied = folder.split(separator: "/").map(String.init)
            guard parts.count >= denied.count else { return false }
            return (0...(parts.count - denied.count)).contains { Array(parts[$0..<$0 + denied.count]) == denied }
        }
    }

    /// Whether `head` (a file's first bytes) begins a movie: an ISO base media `ftyp` box that is not audio only, or
    /// a QuickTime file's leading atom (an older or camera `.mov` may begin with `moov`, `mdat`, `wide`, `free`,
    /// `skip` or `pnot`). A key or a page renamed `.mp4` is never played.
    static func isMovie(_ head: Data) -> Bool {
        let bytes = [UInt8](head.prefix(12))
        guard bytes.count >= 8, let kind = String(bytes: bytes[4..<8], encoding: .ascii) else { return false }
        if kind == "ftyp" {
            let brand = bytes.count >= 12 ? String(bytes: bytes[8..<12], encoding: .ascii) : nil
            return !["M4A ", "M4B ", "M4P "].contains(brand ?? "")
        }
        return ["moov", "mdat", "wide", "free", "skip", "pnot"].contains(kind)
    }
}

/// A recording of the Mac's, read to a local copy on this phone (``ChiefLocalVideo``).
public struct ChiefMacMovie: Sendable {
    /// The local copy the player reads.
    public let url: URL
    public let byteCount: Int64
    /// Its length, display size and first frame, as a video sent from the phone has them.
    public let video: ConversationVideoInfo
    /// Keeps the copy on disk while a message shows it (a `ManagedPreviewFile`).
    let keep: (any Sendable)?

    public init(url: URL, byteCount: Int64, video: ConversationVideoInfo, keep: (any Sendable)? = nil) {
        self.url = url
        self.byteCount = byteCount
        self.video = video
        self.keep = keep
    }

    /// The movie at `url` (a copy read from the Mac), or nil when its first bytes are not a movie's or the
    /// player cannot tell its length (a recording still being written, a damaged file): it stays a link.
    static func read(_ url: URL, keep: (any Sendable)? = nil) async -> ChiefMacMovie? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        let head = (try? handle.read(upToCount: 12)) ?? Data()
        try? handle.close()
        guard ChiefLocalVideo.isMovie(head) else { return nil }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        return await described(url, byteCount: size, keep: keep)
    }

    /// A recording streamed from the Mac (`cmux-stream:`, CmuxStreamingVideo): `head` is its first
    /// bytes. Its length, size and first frame come from the bytes the player reads for them (the
    /// movie's index and one frame), never the whole file.
    static func streamed(_ url: URL, byteCount: Int64, head: Data) async -> ChiefMacMovie? {
        guard ChiefLocalVideo.isMovie(head) else { return nil }
        return await described(url, byteCount: byteCount, keep: nil)
    }

    private static func described(_ url: URL, byteCount: Int64, keep: (any Sendable)?) async -> ChiefMacMovie? {
        #if canImport(CmuxConversationUI)
        // The same facts and poster a video sent from the phone gets (one rule for both).
        let video = await ConversationVideoInfo.describe(StreamingVideo.asset(for: url))
        guard video.durationMs > 0 else { return nil }
        return ChiefMacMovie(url: url, byteCount: byteCount, video: video, keep: keep)
        #else
        // Only the phone plays them (the video bubble is UIKit's).
        return nil
        #endif
    }

    /// The video bubble for the recording at `path` in message `messageID` (the same path in a later message
    /// is a new recording, with its own first frame).
    func attachment(path: String, messageID: String) -> ConversationAttachment {
        ConversationAttachment(
            id: "mac-video:\(messageID):\(path)", kind: .video, width: video.width, height: video.height, url: url,
            file: ConversationFileInfo(name: (path as NSString).lastPathComponent, mimeType: nil, byteCount: byteCount),
            video: video
        )
    }
}

/// Reads a Chief message's recordings from its Mac (``LinkFileArtifactSource/loadMovie(path:maximumBytes:)``).
public struct ChiefMacMovies: Sendable {
    let load: @Sendable (String) async -> ChiefMacMovie?

    init(load: @escaping @Sendable (String) async -> ChiefMacMovie?) {
        self.load = load
    }

    /// Recordings read over `source`'s link: a large one streamed as it plays (any size: only its
    /// index and first frame load before a tap), a small one read whole, at most
    /// ``ChiefLocalVideo/maximumBytes``.
    public static func over(_ source: LinkFileArtifactSource) -> ChiefMacMovies {
        ChiefMacMovies { path in
            switch try? await source.openMovie(path: path, maximumBytes: ChiefLocalVideo.maximumBytes) {
            case .local(let file): return await ChiefMacMovie.read(file.url, keep: file)
            case .stream(let url, let byteCount, let head): return await ChiefMacMovie.streamed(url, byteCount: byteCount, head: head)
            case nil: return nil
            }
        }
    }
}

/// The recording reader a Chief backend uses, which the session may set after the backend is made.
final class ChiefMacMovieSource: @unchecked Sendable {
    private let lock = NSLock()
    private var movies: ChiefMacMovies?

    var current: ChiefMacMovies? { lock.withLock { movies } }

    func set(_ movies: ChiefMacMovies?) {
        lock.withLock { self.movies = movies }
    }
}
