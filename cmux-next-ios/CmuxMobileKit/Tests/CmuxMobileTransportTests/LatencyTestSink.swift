import CmuxSurfaceLatency
import CmuxTelemetryUplink
import Foundation
#if canImport(os)
import os
#endif

/// A recorder the code under test reports to, with what it sent. Reading ``samples`` or
/// ``summaryList`` closes the window first, so a test sees the `latency_window` records as the
/// uplink would.
final class LatencyTestSink: Sendable {
    struct Sample: Equatable {
        var surface: LatencySurface
        var op: String
        var outcome: LatencyOutcome
    }

    private let sent = OSAllocatedUnfairLock(initialState: [TelemetryRecord]())
    let recorder: LatencyRecorder

    init() {
        let sent = sent
        recorder = LatencyRecorder(clock: ForegroundClock(), submit: { record in sent.withLock { $0.append(record) } },
                                   observesClock: false)
    }

    /// A reporter on this recorder with the real clock and a fixed link.
    var reporter: SurfaceLatencyReporter {
        SurfaceLatencyReporter(recorder: recorder, context: { .init(transport: .webrtc, path: .lan) })
    }

    /// Every timed sample, one entry per recorded duration (order within a key is not kept).
    var samples: [Sample] {
        records.flatMap { record -> [Sample] in
            guard let surface = record.latencyCode("surface").flatMap(LatencySurface.init(rawValue:)), let op = record.latencyCode("op") else { return [] }
            return [(LatencyOutcome.ok, "ok_count"), (.fail, "fail_count"), (.timeout, "timeout_count")].flatMap { outcome, key in
                Array(repeating: Sample(surface: surface, op: op, outcome: outcome), count: Int(record.latencyNumber(key) ?? 0))
            }
        }
    }

    /// The windows that carry bytes (a transfer's size beside its duration).
    var summaryList: [TelemetryRecord] { records.filter { $0.latencyNumber("bytes") != nil } }

    private var records: [TelemetryRecord] {
        recorder.flush()
        return sent.withLock { $0 }
    }
}

extension TelemetryRecord {
    func latencyCode(_ key: String) -> String? {
        if case .code(let value)? = fields[key] { return value }
        return nil
    }

    func latencyNumber(_ key: String) -> Double? {
        if case .number(let value)? = fields[key] { return value }
        return nil
    }
}
