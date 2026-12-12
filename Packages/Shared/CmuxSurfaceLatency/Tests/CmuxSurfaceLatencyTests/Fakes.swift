import CmuxSurfaceLatency
import CmuxTelemetryUplink
import Foundation
import os

/// A clock the test moves by hand. It drives both the reporter (nanoseconds) and the recorder's
/// foreground clock (seconds), so a sample is measured and judged on the same time. Starts at
/// 1 s so no reading is 0 (inactive).
final class FakeClock: Sendable {
    private let nanos = OSAllocatedUnfairLock(initialState: UInt64(1_000_000_000))

    func advance(ms: Double) { nanos.withLock { $0 += UInt64(ms * 1_000_000) } }
    var now: UInt64 { nanos.withLock { $0 } }
    var read: @Sendable () -> UInt64 { { [self] in now } }
    var seconds: @Sendable () -> TimeInterval { { [self] in Double(now) / 1_000_000_000 } }
}

/// The `latency_window` records a recorder sent. Reading closes its window first, as leaving the
/// foreground would.
final class FakeSink: Sendable {
    struct Sample: Equatable {
        var surface: LatencySurface
        var op: String
        /// The slowest of the window's ok durations (the duration itself when there is one); 0 for fail and timeout.
        var ms: Double
        var outcome: LatencyOutcome
        var context: LatencyContext
        var appForeground: Bool
    }

    private let sent = OSAllocatedUnfairLock(initialState: [TelemetryRecord]())
    let recorder: LatencyRecorder
    let foreground: ForegroundClock

    init(clock: FakeClock) {
        let sent = sent
        foreground = ForegroundClock(now: clock.seconds)
        recorder = LatencyRecorder(clock: foreground, submit: { record in sent.withLock { $0.append(record) } }, observesClock: false)
    }

    /// Every window sent so far, after closing the open one.
    var windows: [TelemetryRecord] {
        recorder.flush()
        return sent.withLock { $0 }
    }

    /// One entry per counted sample, ordered by op then outcome (ok, fail, timeout): ok ones with the window's slowest duration.
    var samples: [Sample] {
        let all: [Sample] = windows.flatMap { record -> [Sample] in
            guard let surface = record.code("surface").flatMap(LatencySurface.init(rawValue:)), let op = record.code("op") else { return [] }
            let context = LatencyContext(transport: record.code("transport").flatMap(LatencyRecorder.Transport.init(rawValue:)),
                                         path: record.code("path").flatMap(LatencyRecorder.Path.init(rawValue:)),
                                         network: record.code("network").flatMap(LatencyRecorder.Network.init(rawValue:)))
            let foreground = record.flag("app_foreground") ?? true
            let slowest = record.histogram("latency_ms")?.max ?? 0
            return [(LatencyOutcome.ok, "ok_count", slowest), (.fail, "fail_count", 0), (.timeout, "timeout_count", 0)].flatMap { outcome, key, ms in
                Array(repeating: Sample(surface: surface, op: op, ms: ms, outcome: outcome, context: context, appForeground: foreground),
                      count: Int(record.number(key) ?? 0))
            }
        }
        func rank(_ outcome: LatencyOutcome) -> Int {
            switch outcome {
            case .ok: 0
            case .fail: 1
            case .timeout: 2
            }
        }
        return all.sorted(by: { (lhs: Sample, rhs: Sample) -> Bool in (lhs.op, rank(lhs.outcome)) < (rhs.op, rank(rhs.outcome)) })
    }

    /// The windows that carry the counters of a surface beside (or without) its durations.
    func windows(_ surface: LatencySurface) -> [TelemetryRecord] {
        windows.filter { $0.code("surface") == surface.rawValue }
    }
}

extension TelemetryRecord {
    func code(_ key: String) -> String? {
        if case .code(let value)? = fields[key] { return value }
        return nil
    }

    func number(_ key: String) -> Double? {
        if case .number(let value)? = fields[key] { return value }
        return nil
    }

    func flag(_ key: String) -> Bool? {
        if case .flag(let value)? = fields[key] { return value }
        return nil
    }

    func histogram(_ key: String) -> LogHistogram? {
        if case .histogram(let value)? = fields[key] { return value }
        return nil
    }
}

/// A reporter on a fake clock over a recorder with a fixed link context.
struct Rig {
    let clock = FakeClock()
    let sink: FakeSink
    let reporter: SurfaceLatencyReporter

    init(context: LatencyContext = LatencyContext(transport: .webrtc, path: .turn, network: .wifi)) {
        sink = FakeSink(clock: clock)
        reporter = SurfaceLatencyReporter(recorder: sink.recorder, context: { context }, clock: clock.read)
    }

    /// The app leaves the front, as UIKit's notification does (``TelemetryLifecycle`` forwards it).
    func goBackground() { sink.foreground.enterBackground() }
    func comeToFront() { sink.foreground.enterForeground() }
}
