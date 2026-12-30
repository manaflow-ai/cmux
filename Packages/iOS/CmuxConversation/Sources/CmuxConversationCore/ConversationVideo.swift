import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A video attachment's details, as Messages shows a video in the bubble: its poster (the first
/// frame) with a play glyph and its length. The same facts the conversation owner keeps on a video's
/// `attachment` part (`duration_ms`, `width`, `height` and its `poster` derived image).
public struct ConversationVideoInfo: Sendable, Hashable, Codable {
    public var durationMs: Int
    /// The display size, the track's preferred transform applied (0 when unknown).
    public var width: Int
    public var height: Int
    /// The poster's JPEG bytes: made on the phone for a video it sends, read from the owner for one it
    /// receives. Nil until then (the bubble shows its placeholder).
    public var poster: Data?

    public init(durationMs: Int, width: Int, height: Int, poster: Data? = nil) {
        self.durationMs = durationMs
        self.width = width
        self.height = height
        self.poster = poster
    }

    /// `seconds` as whole milliseconds; 0 for a length that is not a real one (not finite, negative, or
    /// beyond a billion seconds, which a damaged or crafted movie header can claim): such a value would
    /// trap when made an `Int`.
    public static func durationMs(seconds: Double) -> Int {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return 0 }
        return Int((seconds * 1000).rounded())
    }

    /// The length a video's badge shows: `0:07`, `12:03`, `1:02:03`.
    public var clock: String { Self.clock(ms: durationMs) }

    /// `ms` as Photos and Messages write a video's length: `m:ss`, or `h:mm:ss` from an hour on. A
    /// video under half a second still reads `0:01`, never `0:00`.
    public static func clock(ms: Int) -> String {
        let total = ms > 0 ? max(1, Int((Double(ms) / 1000).rounded())) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = String(format: "%02d", total % 60)
        return hours > 0 ? "\(hours):\(String(format: "%02d", minutes)):\(seconds)" : "\(minutes):\(seconds)"
    }
}

/// What a picked video must meet before it is sent: the conversation owner's limits (cmux-tui
/// spec/commands.md `conversation-attachment-upload`, the Cloud owner's `ATTACHMENT_LIMITS`): at most
/// 100 MB a file, and a JPEG poster of at most 2 MB. A video over the file limit is made again once at
/// 720p (an agent reads a video's frames, not its bit rate); one still over it is refused with a
/// message that says so, never cut short.
public struct ConversationVideoPolicy {
    public init() {}
    /// 100 MB (decimal, as the owners count).
    public static let ownerMaxBytes: Int64 = 100_000_000

    /// The limit a picked video is held to: the owner's. A DEBUG build takes a smaller one from the
    /// `cmux-mobile-video-limit-bytes` default (a launch argument), so a simulator run shows the
    /// 720p copy and the refusal with a short sample video instead of a 100 MB one.
    public static var maxBytes: Int64 {
        #if DEBUG
        let override = Int64(UserDefaults.standard.integer(forKey: "cmux-mobile-video-limit-bytes"))
        if override > 0 { return min(override, ownerMaxBytes) }
        #endif
        return ownerMaxBytes
    }
    /// The owner's poster limit.
    public static let posterMaxBytes = 2_000_000
    /// The poster's long side, as the Mac's Home makes it (`AttachmentMedia.inspectMovie`).
    public static let posterMaxPixel = 1280

    /// How one picked video goes.
    public enum Plan: Sendable, Hashable {
        /// As picked (its location removed); made again at 720p if the copy comes out over the limit.
        case original
        /// Made again at 720p first: the original is over the limit.
        case compressed
        /// Over the limit even at 720p: refused before any copy is made.
        case tooLarge
    }

    /// `originalBytes`: the picked file's size, nil when unknown (a Photos edit, made on request);
    /// `compressedEstimate`: the 720p copy's estimated size, nil when it cannot be estimated. An
    /// unknown size is tried: every copy is measured before it is sent.
    public static func plan(originalBytes: Int64?, compressedEstimate: Int64?) -> Plan {
        guard let originalBytes, !accepts(byteCount: originalBytes) else { return .original }
        if let compressedEstimate, !accepts(byteCount: compressedEstimate) { return .tooLarge }
        return .compressed
    }

    /// Whether a file of `byteCount` bytes fits the owner's limit (an empty file never does).
    public static func accepts(byteCount: Int64) -> Bool {
        byteCount > 0 && byteCount <= maxBytes
    }

    /// The owner's type of a video file by its extension: MP4 or QuickTime, the two video types both
    /// owners take; nil for any other extension.
    public static func mimeType(forExtension fileExtension: String) -> String? {
        switch fileExtension.lowercased() {
        case "mp4", "m4v": "video/mp4"
        case "mov", "qt": "video/quicktime"
        default: nil
        }
    }
}

/// Backends that carry videos adopt this beside `ConversationBackend`: the bytes go up with the poster
/// and the facts in `video`, so every client draws the video without reading it whole.
public protocol ConversationVideoBackend: ConversationBackend {
    func uploadVideoAttachment(_ data: Data, info: ConversationFileInfo, video: ConversationVideoInfo) async throws -> ConversationAttachment
    /// A video's bytes, read when it is played: a received message carries its poster, not the video.
    func videoData(for attachment: ConversationAttachment) async throws -> Data
}

extension ConversationVideoBackend {
    public func videoData(for attachment: ConversationAttachment) async throws -> Data {
        throw ConversationVideoUnavailable()
    }
}

/// Part of a video's bytes and the whole file's size (-1 when the owner did not say).
public struct ConversationVideoRange: Sendable, Equatable {
    public var data: Data
    public var byteCount: Int64

    public init(data: Data, byteCount: Int64) {
        self.data = data
        self.byteCount = byteCount
    }
}

/// A backend that reads a video's bytes in parts: a large video then streams as it plays
/// (CmuxStreamingVideo) instead of being read whole first.
public protocol ConversationVideoRangeBackend: ConversationVideoBackend {
    /// At most `length` bytes from `offset`; fewer only at the file's end.
    func videoBytes(for attachment: ConversationAttachment, offset: Int64, length: Int) async throws -> ConversationVideoRange
}

/// A video no read can produce (a backend that reads no videos, an id the owner never stored): playing
/// it fails at once instead of retrying.
public struct ConversationVideoUnavailable: Error, Sendable, Equatable {
    public init() {}
}

extension ConversationBackend {
    /// Uploads a video. A backend that takes files but not videos gets it as a file (its bubble then
    /// shows the document); one that takes neither refuses it, so the send fails visibly instead of
    /// dropping the video.
    public func uploadVideo(_ data: Data, info: ConversationFileInfo, video: ConversationVideoInfo) async throws -> ConversationAttachment {
        if let videos = self as? any ConversationVideoBackend {
            return try await videos.uploadVideoAttachment(data, info: info, video: video)
        }
        if self is any ConversationFileBackend { return try await uploadFile(data, info: info) }
        throw ConversationBackendError(code: -1, message: "videos are not supported")
    }
}

extension ConversationStore {
    /// A video's bytes to play: the copy a message sent from here keeps, else its URL's, else the
    /// backend's (``ConversationVideoBackend/videoData(for:)``). A failed read is retried on its own
    /// (``ConversationRetry``, while the tile's play disc spins); only ``ConversationVideoUnavailable``
    /// fails at once.
    public func videoData(for attachment: ConversationAttachment) async throws -> Data {
        if let local = attachment.localData { return local }
        if attachment.isMissingLocalCopy { throw ConversationVideoUnavailable() }
        let retrying: (any Error) -> Bool = { !($0 is ConversationVideoUnavailable) }
        if let url = attachment.url {
            return try await ConversationRetry.run(retrying: retrying) { try await URLSession.shared.data(from: url).0 }
        }
        if let videos = backend as? any ConversationVideoBackend {
            return try await ConversationRetry.run(retrying: retrying) { try await videos.videoData(for: attachment) }
        }
        throw ConversationVideoUnavailable()
    }
}

/// Reads a video's bytes in parts (``ConversationStore/videoRangeReader(for:)``).
public typealias ConversationVideoRangeReader = @Sendable (_ offset: Int64, _ length: Int) async throws -> ConversationVideoRange

extension ConversationStore {
    /// A reader of the video's bytes in parts, when its bytes are the backend's to read
    /// (``ConversationVideoRangeBackend``): not held here, and with no URL of their own. Nil: the
    /// video plays from ``videoData(for:)`` or its URL, as before.
    public func videoRangeReader(for attachment: ConversationAttachment) -> ConversationVideoRangeReader? {
        guard attachment.kind == .video, attachment.localData == nil, attachment.url == nil,
              let videos = backend as? any ConversationVideoRangeBackend else { return nil }
        return { offset, length in try await videos.videoBytes(for: attachment, offset: offset, length: length) }
    }
}

extension ConversationAttachment {
    /// The address a video plays from directly, without reading its bytes: its URL when it has no bytes
    /// of its own, unless that URL is a local file that is gone (a copy a kept transcript still names
    /// after it was removed). Nil: read the bytes (``ConversationStore/videoData(for:)``).
    public var directVideoURL: URL? {
        guard localData == nil, let url else { return nil }
        if url.isFileURL, !FileManager.default.fileExists(atPath: url.path) { return nil }
        return url
    }

    /// Whether this video names a local copy that is gone: no read can bring it back, so playing it
    /// fails at once (the player would open on a missing file).
    public var isMissingLocalCopy: Bool {
        guard localData == nil, let url, url.isFileURL else { return false }
        return !FileManager.default.fileExists(atPath: url.path)
    }
}

extension ConversationMessage {
    /// The message's videos, in order.
    public var videoAttachments: [ConversationAttachment] {
        attachments.filter { $0.kind == .video }
    }

    /// What the bubble stacks as pictures: photos and videos (a video by its poster), in order.
    public var mediaAttachments: [ConversationAttachment] {
        attachments.filter { $0.kind == .image || $0.kind == .video }
    }
}
