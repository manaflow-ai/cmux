import Foundation

/// Where a streamed video's bytes come from: a file on the Mac read in parts over the paired
/// link (`file-preview` with `offset` and `length`), or an attachment the conversation owner
/// stores (`conversation-attachment-read` with `offset` and `length`). The player asks for the
/// parts it needs as it plays and seeks (``StreamingVideoLoader``), so a large video starts on
/// its first megabytes instead of after its last one.
public protocol StreamingVideoSource: Sendable {
    /// The whole file's size in bytes.
    var byteCount: Int64 { get }
    /// The file's type as a uniform type identifier (`public.mpeg-4`, `com.apple.quicktime-movie`).
    var contentType: String { get }
    /// What identifies these bytes across reads and plays (an owner's hash, a Mac's path and file
    /// tag): two streams with one key share their cached bytes.
    var cacheKey: String { get }
    /// At most `length` bytes from `offset`; fewer only at the end of the file. Throws
    /// ``StreamingVideoError/changed`` when the file is no longer the one this source was opened
    /// on, and any other error for a read that may work again (a link that dropped).
    func read(offset: Int64, length: Int) async throws -> Data
    /// The bytes from `offset` to `offset + length` (cut at the file's end), handed to `receive`
    /// in order as they come, so a long read plays from its first bytes. The default reads in
    /// pieces of ``StreamingVideoPolicy/pieceBytes`` with the next piece's request already out
    /// (one round trip per piece hidden behind the piece before); a source whose transport sends a
    /// range as it reads it (`file-preview`) hands over each part as it lands.
    func read(offset: Int64, length: Int, receive: @Sendable (Data) async throws -> Void) async throws
}

extension StreamingVideoSource {
    public func read(offset: Int64, length: Int, receive: @Sendable (Data) async throws -> Void) async throws {
        let end = min(byteCount, offset + Int64(length))
        guard offset < end else { return }
        let piece = Int64(StreamingVideoPolicy.pieceBytes)
        var at = offset
        var data = try await read(offset: at, length: Int(min(piece, end - at)))
        while true {
            guard !data.isEmpty else { throw StreamingVideoError.malformed }
            let next = at + Int64(data.count)
            guard next < end else {
                try await receive(data)
                return
            }
            async let following = read(offset: next, length: Int(min(piece, end - next)))
            try await receive(data)
            data = try await following
            at = next
        }
    }
}

public enum StreamingVideoError: Error, Sendable, Equatable {
    /// The file changed since the stream opened: its bytes no longer fit together.
    case changed
    /// The source stopped answering (the Mac went away) for longer than the stream waits.
    case unavailable(String)
    /// The source answered with bytes that do not fit the read (past the end, wrong offset).
    case malformed
}

extension StreamingVideoError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .changed: "The video changed on the Mac while it played. Open it again."
        case .unavailable(let reason): reason
        case .malformed: "The video couldn't be read."
        }
    }
}

/// Which videos stream and how they are read.
///
/// **The threshold: 4 MiB.** A player needs a movie's index (`moov`, a few hundred KB for a
/// phone clip) and its first second or two of frames before it shows a frame, about 0.5 to 1 MB
/// for a 1080p clip at 4 to 8 Mbit/s. A file of 4 MiB or less is at most about four times that,
/// so reading it whole costs at most a few hundred milliseconds more than streaming on a LAN or
/// tailnet link (50 to 200 Mbit/s), and the whole copy then seeks with no wait and is kept for
/// the next open. Past 4 MiB the whole read's wait grows with the file (a 100 MB recording is
/// 8 s at 100 Mbit/s and over 80 s through a 10 Mbit/s relay) while a stream's first frame stays
/// near one megabyte away. At phone bit rates 4 MiB is 3 to 8 seconds of video, so every clip
/// longer than a few seconds streams.
public struct StreamingVideoPolicy {
    public init() {}
    /// 4 MiB.
    public static let defaultMinimumBytes: Int64 = 4 << 20

    /// The size from which a video streams. A DEBUG build takes another from the
    /// `cmux-mobile-video-stream-min-bytes` default (a launch argument): 1 streams every video,
    /// a huge one streams none (the whole-file path, for a before/after run).
    public static var minimumBytes: Int64 {
        #if DEBUG
        let override = Int64(UserDefaults.standard.integer(forKey: "cmux-mobile-video-stream-min-bytes"))
        if override > 0 { return override }
        #endif
        return defaultMinimumBytes
    }

    /// Whether a video of `byteCount` bytes streams (unknown or empty sizes read whole, as before).
    public static func streams(byteCount: Int64?) -> Bool {
        guard let byteCount, byteCount > 0 else { return false }
        return byteCount > minimumBytes
    }

    /// How long a read waits for its source to come back (a link that dropped and reconnects)
    /// before the player is told the video failed: the file preview's idle limit.
    public static let retryWindow: Duration = .seconds(20)
    /// How far one ordered read of a stream reaches past the byte that started it, and so how far
    /// ahead of the player the next starts (half of it). 6 MiB is about six seconds of an 8 Mbit/s
    /// phone recording: the next read's round trip hides behind 3 MiB still coming, and little
    /// is thrown away after a seek.
    public static var readAheadBytes: Int64 {
        #if DEBUG
        // The streaming runs compare with and without it (`cmux-mobile-video-read-ahead-bytes`, 0: none).
        // A launch argument arrives as a string, a stored default as a number: read both.
        if let set = UserDefaults.standard.object(forKey: "cmux-mobile-video-read-ahead-bytes"),
           let bytes = Int64("\(set)") {
            return max(0, bytes)
        }
        #endif
        return 6 << 20
    }
    /// Whether a stream plays from its first frames instead of waiting for AVFoundation's guess of
    /// "enough" (``StreamingVideo/player(for:)``).
    public static var fastStart: Bool {
        #if DEBUG
        // The streaming runs compare both (`cmux-mobile-video-fast-start`, 0: wait as before).
        if let set = UserDefaults.standard.object(forKey: "cmux-mobile-video-fast-start") {
            return !["0", "false", "NO"].contains("\(set)")
        }
        #endif
        return true
    }

    /// How much the player is answered at a time as a run's bytes land (256 KiB: about a third of
    /// a second of an 8 Mbit/s recording, so its buffered bar moves smoothly).
    public static let answerBytes = 256 * 1024
    /// How far ahead of where a run reads now a wanted byte may be and still be waited for (1 MiB:
    /// half a second at 16 Mbit/s, about one round trip of a relayed link). Farther, a seek starts
    /// its own run there and the old one stops short of it.
    public static let soonBytes: Int64 = 1024 * 1024
    /// The most reads one stream has in flight at once.
    public static let maximumParallelReads = 4
    /// What one request of a source that answers whole requests asks for (``StreamingVideoSource``'s
    /// default ordered read).
    public static let pieceBytes = 512 * 1024
    /// What a new stream reads from its end beside its start: where a recording written as it went
    /// keeps its index (`moov`), which the first frame needs. At most 1 MiB, an eighth of the file.
    public static func tailBytes(of byteCount: Int64) -> Int64 { min(1 << 20, byteCount / 8) }
}
