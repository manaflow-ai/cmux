public import CmuxTelemetryUplink
import Foundation

// The vocabulary of a sample is the shared recorder's (`LatencyRecorder`, CmuxTelemetryUplink): the
// feature surfaces' names here are the same types, so a sample a surface times lands in the same
// `latency_window` records as the link's, with one clock, one window and one suspension rule.

/// The surfaces this package times (the `surface` codes of
/// `cmux-next-ios/contract/telemetry/latency_window.json` that belong to the feature lane;
/// `link_rtt`, `dial` and `ttu` are the link lane's).
public typealias LatencySurface = LatencyRecorder.Surface

/// How a timed operation ended.
public typealias LatencyOutcome = LatencyRecorder.Outcome

/// What a stream shows (`stream_kind` in the catalog).
public typealias StreamKind = LatencyRecorder.StreamKind

/// How the phone reached the Mac when a sample was taken: transport, path and network, as codes
/// of the catalog.
public typealias LatencyContext = LatencyRecorder.Context

/// Counters a surface adds to its window beside the histogram: bytes moved, stream quality, the
/// terminal's input and output counts.
public struct SurfaceSummary: Sendable, Equatable {
    public var surface: LatencySurface
    public var op: String
    public var counters: LatencyRecorder.Counters

    public init(surface: LatencySurface, op: String, counters: LatencyRecorder.Counters) {
        self.surface = surface
        self.op = op
        self.counters = counters
    }
}
