import CmuxMobileTransport
import CmuxSurfaceLatency
import CmuxSurfaceLatencyUplink
import Foundation
import os

/// Starts the iPhone's feature-surface latency recording (RPC by method, terminal echo and render,
/// streams, uploads and downloads, push open; cmux-next-ios/docs/OBSERVABILITY.md) and keeps what
/// each sample is tagged with: the link it rode and whether the app was in the foreground.
///
/// Nothing runs by itself: a sample is recorded into memory by the code that times it, the window
/// closes when a sample arrives after it (or the app goes to the background), and the records go to
/// ``TelemetryUplink``, which decides what leaves the phone.
///
/// The sink is this package's ``SurfaceWindowSink``, the stand-in for the shared `LatencyRecorder`
/// of the link lane: when that lands, ``start()`` adapts the recorder to ``LatencySink`` instead,
/// and nothing else in the kit changes.
public enum PhoneSurfaceLatency {
    private struct Current {
        weak var link: (any MacLink)?
        var cached: LatencyContext?
        var cachedAt: UInt64 = 0
    }

    // lint:allow lock - read from any thread by the sample that is being tagged; the region only
    // reads or stores a few words, never I/O (the link's report is read outside it).
    private static let current = OSAllocatedUnfairLock(initialState: Current())
    private static let sink = OSAllocatedUnfairLock<SurfaceWindowSink?>(initialState: nil)
    /// The link's report is read at most this often for a sample's context: a path changes rarely.
    private static let contextTTL: UInt64 = 5_000_000_000

    /// Installs the sink once per process.
    public static func start() {
        let created = sink.withLock { sink -> SurfaceWindowSink? in
            guard sink == nil else { return nil }
            let created = SurfaceWindowSink()
            sink = created
            return created
        }
        guard let created else { return }
        SurfaceLatencyReporter.shared.install(sink: created, context: { context() })
    }

    /// A Mac's link is serving the app: samples are tagged with how it travels.
    public static func linkServed(_ link: any MacLink) {
        current.withLock {
            $0.link = link
            $0.cached = nil
        }
    }

    /// The app moved between the foreground and the background (`ScenePhase`): a window in the
    /// background goes out, and samples that span the change are dropped.
    public static func sceneChanged(isBackground: Bool) {
        SurfaceLatencyReporter.shared.setForeground(!isBackground)
        if isBackground { sink.withLock { $0 }?.flush() }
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
