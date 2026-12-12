import CmuxMobileTransport
import CmuxSurfaceLatency
import CmuxTelemetryUplink
import Foundation
import os

/// Starts the iPhone's feature-surface latency recording (RPC by method, terminal echo and render,
/// streams, uploads and downloads, push open; cmux-next-ios/docs/OBSERVABILITY.md) and keeps what
/// each sample is tagged with: the link it rode.
///
/// Nothing runs by itself: a sample is recorded into the shared ``LatencyRecorder`` by the code
/// that times it. The recorder owns the window, the foreground clock and the suspension rule (the
/// app's lifecycle reaches it through ``TelemetryLifecycle``), and its records go to
/// ``TelemetryUplink``, which decides what leaves the phone.
public enum PhoneSurfaceLatency {
    private struct Current {
        weak var link: (any MacLink)?
        var cached: LatencyContext?
        var cachedAt: UInt64 = 0
    }

    // lint:allow lock - read from any thread by the sample that is being tagged; the region only
    // reads or stores a few words, never I/O (the link's report is read outside it).
    private static let current = OSAllocatedUnfairLock(initialState: Current())
    /// The link's report is read at most this often for a sample's context: a path changes rarely.
    private static let contextTTL: UInt64 = 5_000_000_000

    /// Tags the process's samples with how the link travels. Safe to call again.
    public static func start() {
        SurfaceLatencyReporter.shared.install(context: { context() })
    }

    /// A Mac's link is serving the app: samples are tagged with how it travels.
    public static func linkServed(_ link: any MacLink) {
        current.withLock {
            $0.link = link
            $0.cached = nil
        }
    }

    /// How the link looks now, for the sample being recorded.
    static func context() -> LatencyContext {
        let now = SurfaceLatencyReporter.systemClock()
        let (link, cached, cachedAt) = current.withLock { ($0.link, $0.cached, $0.cachedAt) }
        if let cached, now &- cachedAt < contextTTL { return cached }
        let context = LatencyContext(reading: link?.linkReading)
        current.withLock {
            $0.cached = context
            $0.cachedAt = now
        }
        return context
    }
}
