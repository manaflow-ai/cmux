import CmuxSurfaceLatency
import Foundation

/// A clock the test moves by hand, in nanoseconds. Starts at 1 s so no reading is 0 (inactive).
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000

    func advance(ms: Double) { lock.withLock { nanos += UInt64(ms * 1_000_000) } }
    var now: UInt64 { lock.withLock { nanos } }
    var read: @Sendable () -> UInt64 { { [self] in now } }
}

/// Keeps what it is given.
final class FakeSink: LatencySink, @unchecked Sendable {
    struct Sample: Equatable {
        var surface: LatencySurface
        var op: String
        var ms: Double
        var outcome: LatencyOutcome
        var context: LatencyContext
    }

    private let lock = NSLock()
    private var recorded: [Sample] = []
    private var summaries: [SurfaceSummary] = []

    var samples: [Sample] { lock.withLock { recorded } }
    var summaryList: [SurfaceSummary] { lock.withLock { summaries } }

    func record(surface: LatencySurface, op: String, ms: Double, outcome: LatencyOutcome, context: LatencyContext) {
        lock.withLock { recorded.append(Sample(surface: surface, op: op, ms: ms, outcome: outcome, context: context)) }
    }

    func recordSummary(_ summary: SurfaceSummary) {
        lock.withLock { summaries.append(summary) }
    }
}

/// A reporter on a fake clock and a fake sink, with a fixed link context.
struct Rig {
    let clock = FakeClock()
    let sink = FakeSink()
    let reporter: SurfaceLatencyReporter

    init(context: LatencyContext = LatencyContext(transport: "webrtc", path: "turn", network: "wifi")) {
        reporter = SurfaceLatencyReporter(sink: sink, context: { context }, clock: clock.read)
    }
}
