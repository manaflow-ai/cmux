#if DEBUG
import Foundation

/// DEBUG: the demo scenes' slow Mac, for the streaming runs (`-cmux-mobile-video-stream-demo`,
/// VideoStreamingUITests). A local file served at a link's speed, so a whole read and a stream
/// pay the same bytes per second and their first frames compare fairly, and a link that drops
/// mid-stream on cue.
///
/// Defaults (launch arguments): `cmux-mobile-video-kbps` the link's speed in kbit/s (4000, a relayed
/// link); `cmux-mobile-video-rtt-ms` each read's round trip before its bytes come (0; reads in
/// flight at once wait theirs together, as a relayed link's channel set-up does);
/// `cmux-mobile-video-drop-at-bytes` drop the link once that many bytes were served;
/// `cmux-mobile-video-drop-seconds` for that long (0: for good).
public struct StreamingVideoDemo {
    public init() {}
    public static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-cmux-mobile-video-stream-demo") }

    public static var bytesPerSecond: Int {
        let kbps = UserDefaults.standard.integer(forKey: "cmux-mobile-video-kbps")
        return (kbps > 0 ? kbps : 4000) * 1000 / 8
    }

    /// The demo link's round trip, paid once per read.
    public static var roundTrip: Duration {
        .milliseconds(max(0, UserDefaults.standard.integer(forKey: "cmux-mobile-video-rtt-ms")))
    }

    /// Waits as long as `byteCount` bytes take on the demo link (a whole read), through its drops.
    public static func wholeRead(byteCount: Int64) async throws {
        try await Task.sleep(for: roundTrip)
        var sent: Int64 = 0
        let step: Int64 = 256 * 1024
        while sent < byteCount {
            let piece = min(step, byteCount - sent)
            try await DemoLink.shared.pass(Int(piece))
            sent += piece
        }
    }

    /// The demo Mac's file at `url`, read in parts at the demo link's speed.
    public struct ThrottledFileSource: StreamingVideoSource {
        public let url: URL
        public let byteCount: Int64
        public let contentType: String
        public var cacheKey: String { "demo:\(url.path):\(byteCount)" }

        public init(url: URL) {
            self.url = url
            byteCount = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            contentType = url.pathExtension.lowercased() == "mov" ? "com.apple.quicktime-movie" : "public.mpeg-4"
        }

        public func read(offset: Int64, length: Int) async throws -> Data {
            let count = Int(min(Int64(length), byteCount - offset))
            guard count > 0 else { return Data() }
            try await Task.sleep(for: StreamingVideoDemo.roundTrip)
            try await DemoLink.shared.pass(count)
            return try part(offset, count)
        }

        /// As the Mac's `file-preview` sends a range: one round trip, then each 64 KiB as it crosses.
        public func read(offset: Int64, length: Int, receive: @Sendable (Data) async throws -> Void) async throws {
            let count = Int(min(Int64(length), byteCount - offset))
            guard count > 0 else { return }
            try await Task.sleep(for: StreamingVideoDemo.roundTrip)
            var at = offset
            let end = offset + Int64(count)
            while at < end {
                let piece = Int(min(64 * 1024, end - at))
                try await DemoLink.shared.pass(piece)
                try await receive(try part(at, piece))
                at += Int64(piece)
            }
        }

        private func part(_ offset: Int64, _ count: Int) throws -> Data {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: count) ?? Data()
        }
    }

    /// The demo link: one byte budget for every read, and its drop.
    actor DemoLink {
        static let shared = DemoLink()
        private var served: Int64 = 0
        private var droppedAt: ContinuousClock.Instant?
        private var nextFree = ContinuousClock.now

        func pass(_ count: Int) async throws {
            // In 64 KiB pieces: reads in flight at once share the link a piece each in turn, and a
            // read cancelled part way (a seek, the read ahead dropped) stops using it, as a closed
            // channel does on the real link.
            var left = count
            while left > 0 {
                let piece = min(left, 64 * 1024)
                try checkDrop()
                served += Int64(piece)
                let start = max(ContinuousClock.now, nextFree)
                nextFree = start + .microseconds(Int64(piece) * 1_000_000 / Int64(max(1, StreamingVideoDemo.bytesPerSecond)))
                try await Task.sleep(until: nextFree, clock: .continuous)
                left -= piece
            }
        }

        private func checkDrop() throws {
            let defaults = UserDefaults.standard
            let dropAt = Int64(defaults.integer(forKey: "cmux-mobile-video-drop-at-bytes"))
            let dropSeconds = defaults.integer(forKey: "cmux-mobile-video-drop-seconds")
            guard dropAt > 0, served >= dropAt else { return }
            let started = droppedAt ?? .now
            droppedAt = started
            if dropSeconds == 0 || ContinuousClock.now - started < .seconds(dropSeconds) {
                throw StreamingVideoError.unavailable("The demo Mac went offline.")
            }
        }
    }
}
#endif
