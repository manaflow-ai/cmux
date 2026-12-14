#if os(iOS)
import CmuxScreenKit
import CmuxSurfaceLatency
import Foundation

/// A Mac screen stream's start time, fps, decode drops, freezes and bitrate for the `stream_*`
/// latency surfaces (OBSERVABILITY.md), `stream_kind` `gui`. It reads what the session already
/// polls from WebRTC (``ScreenSession/onStreamStats``): no timer, no extra stats call, and nothing
/// but the stream's own numbers (never an address, a name or a frame).
///
/// The host does not stamp screen frames, so there is no `stream_frame_age` for a GUI stream.
@MainActor
final class ScreenStreamLatency {
    static let flushInterval: UInt64 = 60_000_000_000

    private var tracker = StreamQualityTracker(kind: .gui)
    private let reporter: SurfaceLatencyReporter
    private var started = false
    private var flushedAt: UInt64 = 0

    init(reporter: SurfaceLatencyReporter = .shared) {
        self.reporter = reporter
    }

    /// The stream is being asked for (the first connect, or a reattach).
    func connecting() {
        flush()
        tracker.requested(at: reporter.now())
        started = false
    }

    /// One stats sample from the session.
    func stats(_ stats: ScreenSession.LiveStats) {
        // The app is in the background: WebRTC's numbers then say nothing about the person's view.
        guard reporter.isForeground else {
            tracker.pause()
            return
        }
        let now = reporter.now()
        if !started, stats.framesDecoded > 0 {
            started = true
            if let startMs = tracker.frame(at: now).startMs {
                reporter.emit(surface: .streamStart, op: StreamKind.gui.rawValue, nanos: UInt64(max(0, startMs) * 1_000_000), outcome: .ok)
            }
        }
        guard started else { return }
        tracker.stats(at: now, fps: stats.fps > 0 ? stats.fps : nil, framesDropped: stats.framesDropped,
                      freezeCount: stats.freezeCount, freezeSeconds: stats.freezeSeconds)
        tracker.bitrate(kbps: stats.kilobytesPerSecond * 8, at: now)
        if now &- flushedAt >= Self.flushInterval {
            if flushedAt != 0 { flush() } else { flushedAt = now }
        }
    }

    /// The stream ended or is starting over: its window goes out.
    func flush() {
        let now = reporter.now()
        flushedAt = now
        if let summary = tracker.takeSummary(at: now) { reporter.emitSummary(summary) }
    }
}
#endif
