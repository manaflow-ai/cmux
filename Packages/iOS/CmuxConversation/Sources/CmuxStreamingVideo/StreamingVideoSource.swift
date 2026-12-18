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
    /// How far past the bytes the player asks for a stream fetches at the same time. 6 MiB is about
    /// six seconds of an 8 Mbit/s phone recording: enough reads in flight to fill a relayed link
    /// whose round trip is a few hundred milliseconds, and little to throw away after a seek.
    public static var readAheadBytes: Int64 {
        #if DEBUG
        // The streaming runs compare with and without it (`cmux-mobile-video-read-ahead-bytes`, 0: none).
        if let set = UserDefaults.standard.object(forKey: "cmux-mobile-video-read-ahead-bytes") as? NSNumber {
            return max(0, set.int64Value)
        }
        #endif
        return 6 << 20
    }
    /// Whether a stream plays from its first frames instead of waiting for AVFoundation's guess of
    /// "enough" (``StreamingVideo/player(for:)``).
    public static var fastStart: Bool {
        #if DEBUG
        // The streaming runs compare both (`cmux-mobile-video-fast-start`, 0: wait as before).
        if let set = UserDefaults.standard.object(forKey: "cmux-mobile-video-fast-start") as? NSNumber {
            return set.boolValue
        }
        #endif
        return true
    }

    /// The most reads one stream has in flight at once.
    public static let maximumParallelReads = 6
}
