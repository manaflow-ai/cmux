import AVFoundation
import Foundation
import os

/// The one way every video in the app is played: chat attachments, Chief's recordings, file and
/// artifact previews, and their thumbnails.
///
/// A small video keeps its plain URL (a local copy read whole, or a web address AVFoundation
/// reads itself). A large one (``StreamingVideoPolicy``) is registered here with the source its
/// bytes come from and gets a `cmux-stream:` URL; ``asset(for:)`` makes that URL an asset whose
/// reads go through ``StreamingVideoLoader``, so the native player plays it as it arrives, shows
/// the bytes come in on its scrubber, and reads the part a seek needs. Because a stream is a URL,
/// it travels through every surface the way a file URL does (an attachment's `url`, an artifact's
/// `.file`), and each surface opens it with ``asset(for:)`` / ``player(for:)``, never
/// `AVPlayer(url:)` or `AVURLAsset(url:)` directly.
public struct StreamingVideo {
    public init() {}
    public static let scheme = "cmux-stream"

    static let log = Logger(subsystem: "dev.cmux.mobile", category: "streaming-video")
    private static let registry = Registry()

    /// A `cmux-stream:` URL that plays `source`. The same source (by ``StreamingVideoSource/cacheKey``)
    /// gets the URL and bytes it already has.
    public static func register(_ source: any StreamingVideoSource, fileExtension: String = "mp4",
                                chunkBytes: Int = 512 * 1024) -> URL {
        registry.register(source, fileExtension: fileExtension, chunkBytes: chunkBytes)
    }

    public static func isStream(_ url: URL) -> Bool { url.scheme == scheme }

    /// The cache behind a stream's URL.
    static func cache(for url: URL) -> StreamingVideoCache? { registry.stream(for: url)?.cache }

    /// Posted when a stream's read failed for good (the link stayed down for the retry window,
    /// or the file changed). ``failedStream(_:)`` names the stream; ``stream(_:isBehind:)`` matches it to a URL.
    public static let didFail = Notification.Name("cmux.streaming-video.did-fail")

    /// The stream a ``didFail`` notification is about.
    public static func failedStream(_ note: Notification) -> ObjectIdentifier? {
        (note.object as? StreamingVideoCache).map(ObjectIdentifier.init)
    }

    /// Whether the failed stream `id` (``failedStream(_:)``) is the one `url` plays.
    public static func stream(_ id: ObjectIdentifier, isBehind url: URL) -> Bool {
        registry.stream(for: url).map { ObjectIdentifier($0.cache) == id } ?? false
    }

    /// The asset for any video URL: a stream's reads through its loader, any other URL as AVFoundation reads it.
    public static func asset(for url: URL) -> AVURLAsset {
        let asset = AVURLAsset(url: url)
        if let stream = registry.stream(for: url) {
            asset.resourceLoader.setDelegate(stream.loader, queue: stream.loader.queue)
            // The asset holds its loader (AVFoundation keeps its delegate weak): a stream evicted
            // from the registry still plays where it is open.
            objc_setAssociatedObject(asset, &loaderKey, stream, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        return asset
    }

    public static func playerItem(for url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset(for: url))
        if isStream(url) {
            // Start on the first frames: a stream's bytes come at the link's speed, and playback
            // that waits to buffer "enough" waits on bytes the person may never watch.
            item.preferredForwardBufferDuration = 8
        }
        return item
    }

    /// A player for any video URL (``asset(for:)``), timed from the person's tap (``markOpen()``)
    /// to its first frame playing, into the log.
    ///
    /// A stream starts on its first frames (``StreamingVideoPolicy/fastStart``): AVFoundation's
    /// stall guard held a stream until about 4 MB had come (2.2 s on a 16 Mbit/s link, 5.2 s with a
    /// second's round trip per read), and it comes back on once the video plays, so a link slower
    /// than the video still pauses to buffer instead of stuttering.
    @MainActor
    public static func player(for url: URL) -> AVPlayer {
        let player = AVPlayer(playerItem: playerItem(for: url))
        let fastStart = isStream(url) && StreamingVideoPolicy.fastStart
        if fastStart { player.automaticallyWaitsToMinimizeStalling = false }
        StartTiming.watch(player, mode: isStream(url) ? "stream" : "whole", openedAt: StartTiming.takeOpen(),
                          guardStallsOnce: fastStart)
        return player
    }

    /// The person asked for a video (a tap on its tile): the next player's start is timed from now,
    /// so a video read whole first counts its read.
    @MainActor
    public static func markOpen() { StartTiming.open = .now }

    /// Bytes read from the source and held so far for a stream (DEBUG stats, the report).
    public static func stats(for url: URL) async -> Stats? {
        guard let stream = registry.stream(for: url) else { return nil }
        let cache = stream.cache
        return Stats(byteCount: cache.source.byteCount, heldBytes: await cache.heldRanges.byteCount,
                     fetchedBytes: await cache.fetchedBytes, fetches: await cache.fetches, failures: await cache.failures,
                     trace: await cache.trace)
    }

    public struct Stats: Sendable, Equatable {
        public var byteCount: Int64
        public var heldBytes: Int64
        public var fetchedBytes: Int64
        public var fetches: Int
        public var failures: Int
        /// DEBUG: the stream's events (``StreamingVideoCache/trace``).
        public var trace: [String] = []
    }

    /// Forgets every stream and its cached bytes (tests, sign-out).
    public static func removeAll() { registry.removeAll() }

    nonisolated(unsafe) private static var loaderKey: UInt8 = 0

    /// One registered stream: its bytes and the loader that serves them.
    final class Stream: @unchecked Sendable {
        let cache: StreamingVideoCache
        let loader: StreamingVideoLoader
        init(cache: StreamingVideoCache) {
            self.cache = cache
            self.loader = StreamingVideoLoader(cache: cache)
        }
    }

    /// The streams registered this run, newest last. Each stays (a transcript's bubble may play
    /// it again), but only the newest ``limit`` keep their bytes on disk: an older one's cache is
    /// emptied when another comes, and it reads again if it plays again.
    final class Registry: @unchecked Sendable {
        static let limit = 8
        private let lock = NSLock()
        private var streams: [(id: String, key: String, stream: Stream)] = []

        func register(_ source: any StreamingVideoSource, fileExtension: String, chunkBytes: Int) -> URL {
            let safeExtension = fileExtension.filter { $0.isLetter || $0.isNumber }.prefix(8)
            let (id, evicted) = lock.withLock { () -> (String, Stream?) in
                if let index = streams.firstIndex(where: { $0.key == source.cacheKey && $0.stream.cache.source.byteCount == source.byteCount }) {
                    let entry = streams.remove(at: index)
                    streams.append(entry)
                    return (entry.id, nil)
                }
                let id = UUID().uuidString.lowercased()
                streams.append((id, source.cacheKey, Stream(cache: StreamingVideoCache(source: source, chunkBytes: chunkBytes,
                                                                                        readAheadBytes: StreamingVideoPolicy.readAheadBytes))))
                return (id, streams.count > Self.limit ? streams[streams.count - Self.limit - 1].stream : nil)
            }
            if let evicted { Task { await evicted.cache.discard() } }
            return URL(string: "\(StreamingVideo.scheme)://\(id)/video.\(safeExtension.isEmpty ? "mp4" : String(safeExtension))")!
        }

        func stream(for url: URL) -> Stream? {
            guard url.scheme == StreamingVideo.scheme, let id = url.host?.lowercased() else { return nil }
            return lock.withLock { streams.first { $0.id == id }?.stream }
        }

        func removeAll() {
            let all = lock.withLock { () -> [Stream] in
                defer { streams = [] }
                return streams.map(\.stream)
            }
            for stream in all {
                stream.loader.cancelAll()
                Task { await stream.cache.discard() }
            }
        }
    }
}

/// Logs how long a player took from its open to its first frame playing, per mode (`stream`:
/// read as it plays; `whole`: a copy read before the player was made, whose read the caller's
/// `openedAt` covers).
@MainActor
enum StartTiming {
    static var open: ContinuousClock.Instant?
    /// Each player's tap-to-first-frame time, once it played (the DEBUG HUD reads it).
    static var firstFrameMs: [ObjectIdentifier: Int] = [:]
    /// Each player's last seek-to-first-frame-there time (the DEBUG HUD reads it).
    static var seekMs: [ObjectIdentifier: Int] = [:]

    /// The last tap's instant if it was recent (else now), used once.
    static func takeOpen() -> ContinuousClock.Instant {
        defer { open = nil }
        guard let open, ContinuousClock.now - open < .seconds(300) else { return .now }
        return open
    }

    /// Times `player` from `openedAt` to its first frame on screen, then each seek to its first
    /// frame at the new place (its time moving while it plays,
    /// which a player that starts without waiting reports truly; its status says "playing" before
    /// a frame shows). With `guardStallsOnce`, the player's stall guard goes back on then, and is
    /// off again from each seek to the first frame at the new place.
    @MainActor
    static func watch(_ player: AVPlayer, mode: String, openedAt: ContinuousClock.Instant, guardStallsOnce: Bool = false) {
        let key = ObjectIdentifier(player)
        let observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { time in
            let seconds = time.seconds
            MainActor.assumeIsolated { played(key, at: seconds) }
        }
        watches[key] = Watch(player: player, observer: observer, mode: mode, openedAt: openedAt, guardStallsOnce: guardStallsOnce)
    }

    @MainActor
    private static func played(_ key: ObjectIdentifier, at seconds: Double) {
        guard let watch = watches[key] else { return }
        guard let player = watch.player else {
            watches[key] = nil
            return
        }
        if watch.firstAt == nil {
            guard seconds > 0, player.timeControlStatus == .playing else { return }
            watches[key]?.firstAt = .now
            watches[key]?.last = seconds
            if watch.guardStallsOnce { player.automaticallyWaitsToMinimizeStalling = true }
            let ms = milliseconds(since: watch.openedAt)
            StreamingVideo.log.info("video.first_frame mode=\(watch.mode, privacy: .public) ms=\(ms, privacy: .public)")
            firstFrameMs[key] = ms
            note(player, "FIRST")
            return
        }
        // After the first frame: a jump in time is a seek, timed to the first frame past it.
        defer { watches[key]?.last = seconds }
        if abs(seconds - watch.last) > 1.0 {
            // Its stall guard waits for its idea of enough at the new place, which over a slow link
            // was 10 s after the bytes there began to come: off again until a frame shows there.
            if watch.guardStallsOnce { player.automaticallyWaitsToMinimizeStalling = false }
            // A drag of the scrubber seeks many times: timed from the first of them to a frame at the last.
            watches[key]?.seek = (at: watch.seek?.at ?? .now, to: seconds)
            seekMs[key] = nil
            note(player, "SEEK")
            return
        }
        guard let seek = watch.seek, player.timeControlStatus == .playing, seconds > seek.to + 0.02 else { return }
        watches[key]?.seek = nil
        if watch.guardStallsOnce { player.automaticallyWaitsToMinimizeStalling = true }
        let ms = milliseconds(since: seek.at)
        StreamingVideo.log.info("video.seek_frame mode=\(watch.mode, privacy: .public) ms=\(ms, privacy: .public)")
        seekMs[key] = ms
        note(player, "SEEKPLAY")
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private static func note(_ player: AVPlayer, _ event: String) {
        #if DEBUG
        if let url = (player.currentItem?.asset as? AVURLAsset)?.url, let cache = StreamingVideo.cache(for: url) {
            Task { await cache.note(event) }
        }
        #endif
    }

    private struct Watch {
        weak var player: AVPlayer?
        let observer: Any
        let mode: String
        let openedAt: ContinuousClock.Instant
        let guardStallsOnce: Bool
        var firstAt: ContinuousClock.Instant?
        var last: Double = 0
        var seek: (at: ContinuousClock.Instant, to: Double)?
    }

    /// Each watched player, while it lives.
    @MainActor private static var watches: [ObjectIdentifier: Watch] = [:]
}

/// What part of a video has arrived, as fractions of its length: the lighter bar a scrubber draws
/// behind its played part (``AVPlayerItem/loadedTimeRanges``).
public struct StreamingVideoBuffer {
    public init() {}
    /// The item's loaded ranges as sorted, merged fractions of `duration` in 0...1.
    public static func fractions(loaded: [CMTimeRange], duration: CMTime) -> [ClosedRange<Double>] {
        let total = duration.seconds
        guard total.isFinite, total > 0 else { return [] }
        var spans = loaded.compactMap { range -> ClosedRange<Double>? in
            let start = range.start.seconds, length = range.duration.seconds
            guard start.isFinite, length.isFinite, length > 0 else { return nil }
            let lower = min(1, max(0, start / total)), upper = min(1, max(0, (start + length) / total))
            return lower < upper ? lower...upper : nil
        }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Double>] = []
        for span in spans {
            if let last = merged.last, span.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }
        spans = merged
        return spans
    }

    @MainActor
    public static func fractions(of item: AVPlayerItem?) -> [ClosedRange<Double>] {
        guard let item else { return [] }
        return fractions(loaded: item.loadedTimeRanges.map(\.timeRangeValue), duration: item.duration)
    }
}
