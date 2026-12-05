import CmuxSurfaceLatency
import Foundation

/// Keeps every sample the code under test reports.
final class LatencyTestSink: LatencySink, @unchecked Sendable {
    struct Sample: Equatable {
        var surface: LatencySurface
        var op: String
        var outcome: LatencyOutcome
        var ms: Double
    }

    private let lock = NSLock()
    private var recorded: [Sample] = []
    private var summaries: [SurfaceSummary] = []

    var samples: [Sample] { lock.withLock { recorded } }
    var summaryList: [SurfaceSummary] { lock.withLock { summaries } }

    func record(surface: LatencySurface, op: String, ms: Double, outcome: LatencyOutcome, context: LatencyContext) {
        lock.withLock { recorded.append(Sample(surface: surface, op: op, outcome: outcome, ms: ms)) }
    }

    func recordSummary(_ summary: SurfaceSummary) { lock.withLock { summaries.append(summary) } }

    /// A reporter on this sink with the real clock.
    var reporter: SurfaceLatencyReporter { SurfaceLatencyReporter(sink: self, context: { LatencyContext(transport: "webrtc", path: "lan") }) }
}
