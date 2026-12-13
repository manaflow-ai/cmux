import Foundation

/// Quality of one streamed page (browser, GUI or simulator) while it is on screen, from the
/// frames the owner sees. Pure: the owner passes the clock's nanoseconds, so tests drive it with
/// made-up times, and nothing here allocates per frame.
///
/// - **Start**: ``requested(at:)`` to the first frame (`stream_start`).
/// - **Decoded fps**: frames in each whole second that had at least two (a still page sends a
///   frame now and then, which is not a frame rate), p50 over the window.
/// - **Freezes**: no frame for more than ``freezeThreshold`` while the stream is meant to be live.
///   A stream that repeats frames while idle is live all the time (``Mode/continuous``); a GUI stream's
///   own freeze count is read from WebRTC (``Mode/polled``). A browser or simulator page sends
///   frames only when it changes, so it is meant to be live after the person acted on it
///   (``expectFrames(at:)``, called where input goes out) until the next frame arrives.
/// - **Drops**: decoder drops, from the cumulative count the stream reports.
/// - **Bitrate**: p50 of samples taken at most every ``bitrateInterval``.
/// - **Frame age**: host capture to decoded, once per second, only when the host stamps frames.
public struct StreamQualityTracker: Sendable {
    public enum Mode: Sendable {
        /// Frames keep coming while the stream is live (a WebRTC screen share repeats frames when idle).
        case continuous
        /// Frames come when the picture changes: live only after input.
        case onChange
        /// The owner sees no individual frames, only the stream's stats (a WebRTC screen share, polled
        /// already): freezes and drops come from ``stats(at:fps:framesDropped:freezeCount:freezeSeconds:)``.
        case polled
    }

    public static let freezeThreshold: UInt64 = 300_000_000
    public static let bitrateInterval: UInt64 = 5_000_000_000
    static let second: UInt64 = 1_000_000_000
    static let fpsCeiling = 240

    /// What one frame tells the owner to record.
    public struct FrameResult: Sendable, Equatable {
        /// Request to first frame, milliseconds; set once per request.
        public var startMs: Double?
        /// Host capture to decoded, milliseconds; at most once a second, and only when the host stamps frames.
        public var frameAgeMs: Double?
    }

    public let kind: StreamKind
    public let mode: Mode

    private var requestedAt: UInt64 = 0
    private var started = false
    private var expecting = false
    private var expectSince: UInt64 = 0
    private var lastFrameAt: UInt64 = 0
    private var bucket: UInt64 = .max
    private var bucketFrames: UInt32 = 0
    private var fpsCounts = [UInt32](repeating: 0, count: StreamQualityTracker.fpsCeiling + 1)
    private var fpsWindows = 0
    private var frames: UInt32 = 0
    private var freezeCount: UInt32 = 0
    private var freezeNanos: UInt64 = 0
    private var droppedBase: Double?
    private var dropped: Double = 0
    private var bitrates: [Double] = []
    private var lastBitrateAt: UInt64 = 0

    public init(kind: StreamKind, mode: Mode? = nil) {
        self.kind = kind
        self.mode = mode ?? (kind == .gui ? .polled : .onChange)
    }

    /// The stream was asked for (the page opened it). Starts the start-time clock.
    public mutating func requested(at now: UInt64) {
        requestedAt = now
        started = false
        expecting = false
        lastFrameAt = 0
        expectSince = 0
        droppedBase = nil
        statsFreezeBase = nil
    }

    /// The stream is meant to produce frames from `now` (input went to the page; a hidden stream
    /// came back on screen).
    public mutating func expectFrames(at now: UInt64) {
        guard started, mode != .polled, !expecting else { return }
        expecting = true
        expectSince = now
    }

    /// The stream is not meant to produce frames (hidden, app in the background, closed): a quiet
    /// stretch is not a freeze, and the one in progress is forgotten.
    public mutating func pause() {
        expecting = false
        bucket = .max
        bucketFrames = 0
        lastBitrateAt = 0
    }

    /// One decoded frame at `now`; `hostAgeMicros`: its age when it arrived plus the time since, when the host stamps frames.
    @discardableResult
    public mutating func frame(at now: UInt64, hostAgeMicros: Int64? = nil) -> FrameResult {
        var result = FrameResult()
        if !started {
            started = true
            if requestedAt != 0, now >= requestedAt { result.startMs = Double(now - requestedAt) / 1_000_000 }
            if mode == .continuous { expecting = true; expectSince = now }
        } else if expecting {
            let reference = max(lastFrameAt, expectSince)
            if reference != 0, now > reference, now - reference > Self.freezeThreshold {
                freezeCount &+= 1
                freezeNanos &+= now - reference
            }
        }
        lastFrameAt = now
        frames &+= 1
        if mode == .onChange { expecting = false }
        let second = now / Self.second
        if second != bucket {
            closeBucket()
            bucket = second
            if let age = hostAgeMicros, age >= 0 { result.frameAgeMs = Double(age) / 1000 }
        }
        bucketFrames &+= 1
        return result
    }

    private mutating func closeBucket() {
        defer { bucketFrames = 0 }
        guard bucketFrames >= 2 else { return }
        fpsCounts[min(Int(bucketFrames), Self.fpsCeiling)] &+= 1
        fpsWindows += 1
    }

    /// A WebRTC stats sample (a GUI stream, which polls them already): the decoded rate and the
    /// totals since the stream began. Freezes come from WebRTC's own count (`freezeCount`,
    /// `totalFreezesDuration`), which uses its own threshold (a frame gap over three times the
    /// average and 150 ms more), not ``freezeThreshold``.
    public mutating func stats(at now: UInt64, fps: Double?, framesDropped: Double, freezeCount freezes: Double,
                               freezeSeconds: Double) {
        if let fps, fps >= 1, started {
            fpsCounts[min(Int(fps.rounded()), Self.fpsCeiling)] &+= 1
            fpsWindows += 1
        }
        decodeDrops(total: framesDropped)
        if let base = statsFreezeBase {
            let count = freezes - base.count, seconds = freezeSeconds - base.seconds
            if count > 0 {
                freezeCount &+= UInt32(min(count, 1_000_000))
                freezeNanos &+= UInt64(max(0, seconds) * 1_000_000_000)
            }
        }
        statsFreezeBase = (freezes, freezeSeconds)
    }

    private var statsFreezeBase: (count: Double, seconds: Double)?

    /// The stream's cumulative decode drops now; what is new since the last call is counted.
    public mutating func decodeDrops(total: Double) {
        if let base = droppedBase, total > base { dropped += total - base }
        droppedBase = total
    }

    /// A bitrate sample in kbit/s, kept at most every ``bitrateInterval``. Returns whether it was kept.
    @discardableResult
    public mutating func bitrate(kbps: Double, at now: UInt64) -> Bool {
        guard kbps.isFinite, kbps >= 0, lastBitrateAt == 0 || now &- lastBitrateAt >= Self.bitrateInterval else { return false }
        lastBitrateAt = max(now, 1)
        if bitrates.count < 256 { bitrates.append(kbps) }
        return true
    }

    /// The window's numbers, and a fresh window. Nil when the stream showed nothing.
    public mutating func takeSummary(at now: UInt64) -> SurfaceSummary? {
        closeBucket()
        bucket = .max
        // A freeze still going on counts once, from where it began.
        if started, expecting {
            let reference = max(lastFrameAt, expectSince)
            if reference != 0, now > reference, now - reference > Self.freezeThreshold {
                freezeCount &+= 1
                freezeNanos &+= now - reference
                lastFrameAt = now
                expectSince = now
            }
        }
        defer {
            frames = 0
            freezeCount = 0
            freezeNanos = 0
            dropped = 0
            bitrates.removeAll(keepingCapacity: true)
            for index in fpsCounts.indices { fpsCounts[index] = 0 }
            fpsWindows = 0
        }
        guard frames > 0 || fpsWindows > 0 || !bitrates.isEmpty else { return nil }
        return SurfaceSummary(
            surface: .streamQuality, op: kind.rawValue,
            counters: .init(freezeCount: Double(freezeCount), freezeMs: Double(freezeNanos) / 1_000_000,
                            droppedFrames: dropped, decodedFpsP50: fpsP50(), bitrateKbpsP50: bitratesP50()))
    }

    private func fpsP50() -> Double? {
        guard fpsWindows > 0 else { return nil }
        let rank = (fpsWindows + 1) / 2
        var seen = 0
        for (fps, count) in fpsCounts.enumerated() {
            seen += Int(count)
            if seen >= rank { return Double(fps) }
        }
        return nil
    }

    private func bitratesP50() -> Double? {
        guard !bitrates.isEmpty else { return nil }
        return bitrates.sorted()[(bitrates.count - 1) / 2]
    }
}
