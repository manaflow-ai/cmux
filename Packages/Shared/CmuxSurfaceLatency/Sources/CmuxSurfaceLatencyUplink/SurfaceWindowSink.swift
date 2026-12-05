import CmuxSurfaceLatency
import CmuxTelemetryUplink
import Foundation
import os

/// A ``LatencySink`` that keeps one window of samples in memory and turns it into
/// `latency_window` records for the telemetry uplink. It is the stand-in for the shared
/// `LatencyRecorder` (the link lane's PR) until that lands: when it does, the app adapts the
/// recorder to ``LatencySink`` and this type is only a reference for the field mapping.
///
/// Nothing runs in the background. A sample is a lock, a dictionary lookup and one histogram
/// increment; the window closes when a sample arrives after ``windowMs`` has passed, or when the
/// owner calls ``flush()`` (the app leaving the foreground). Keys are the catalog's
/// (`contract/telemetry/latency_window.json`), and a context code the catalog does not list is
/// written as `unknown`, so nothing outside the vocabulary leaves the phone.
public final class SurfaceWindowSink: LatencySink, Sendable {
    public static let defaultWindowMs = 5 * 60 * 1000
    /// The most distinct (surface, op, link) groups one window keeps: a bound on memory and on the
    /// records a window sends, whatever calls come.
    public static let groupLimit = 128

    struct Group: Hashable, Sendable {
        var surface: LatencySurface
        var op: String
        var transport: String
        var path: String
        var network: String?
        var foreground: Bool
    }

    struct Totals: Sendable {
        var histogram = LogHistogram()
        var ok = 0.0, fail = 0.0, timeout = 0.0
        var extraTimeouts = 0.0
        var bytes: Double?
        var freezeCount: Double?, freezeMs: Double?, droppedFrames: Double?
        var fpsP50: Double?, bitrateP50: Double?
        var inputCount: Double?, outputCount: Double?, droppedBytes: Double?, maxQueueBytes: Double?
    }

    private struct State {
        var groups: [Group: Totals] = [:]
        var startedAt: UInt64 = 0
        var wallStart = Date()
    }

    // lint:allow lock - record() is synchronous from any thread; the region only updates a
    // bounded dictionary, never I/O (the records are built and submitted after it).
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let uplink: any TelemetrySubmitting
    private let windowMs: Int
    private let clock: @Sendable () -> UInt64
    private let wall: @Sendable () -> Date

    public init(uplink: any TelemetrySubmitting = TelemetryUplink.shared, windowMs: Int = SurfaceWindowSink.defaultWindowMs,
                clock: @escaping @Sendable () -> UInt64 = SurfaceLatencyReporter.systemClock,
                wall: @escaping @Sendable () -> Date = { Date() }) {
        self.uplink = uplink
        self.windowMs = windowMs
        self.clock = clock
        self.wall = wall
    }

    public func record(surface: LatencySurface, op: String, ms: Double, outcome: LatencyOutcome, context: LatencyContext) {
        let key = Self.group(surface, op, context)
        let closed = update(key) { totals in
            totals.histogram.record(ms)
            switch outcome {
            case .ok: totals.ok += 1
            case .fail: totals.fail += 1
            case .timeout: totals.timeout += 1
            }
        }
        if let closed { submit(closed) }
    }

    public func recordSummary(_ summary: SurfaceSummary) {
        let key = Self.group(summary.surface, summary.op, summary.context)
        let closed = update(key) { totals in
            func add(_ value: Double?, _ target: inout Double?) { if let value { target = (target ?? 0) + value } }
            add(summary.bytes, &totals.bytes)
            add(summary.freezeCount, &totals.freezeCount)
            add(summary.freezeMs, &totals.freezeMs)
            add(summary.droppedFrames, &totals.droppedFrames)
            add(summary.inputCount, &totals.inputCount)
            add(summary.outputCount, &totals.outputCount)
            add(summary.droppedBytes, &totals.droppedBytes)
            totals.extraTimeouts += summary.timeoutCount ?? 0
            if let fps = summary.decodedFpsP50 { totals.fpsP50 = fps }
            if let rate = summary.bitrateKbpsP50 { totals.bitrateP50 = rate }
            if let queue = summary.maxQueueBytes { totals.maxQueueBytes = max(totals.maxQueueBytes ?? 0, queue) }
        }
        if let closed { submit(closed) }
    }

    /// Closes the window now and submits what it holds.
    public func flush() {
        let closed = state.withLock { state -> (groups: [Group: Totals], windowMs: Int, end: Date)? in
            guard !state.groups.isEmpty else { return nil }
            defer { state.groups = [:]; state.startedAt = 0 }
            return (state.groups, Self.elapsedMs(from: state.startedAt, to: clock()), wall())
        }
        if let closed { submit(closed) }
    }

    private func update(_ key: Group, _ change: (inout Totals) -> Void) -> (groups: [Group: Totals], windowMs: Int, end: Date)? {
        let now = clock()
        return state.withLockUnchecked { state in
            var closed: (groups: [Group: Totals], windowMs: Int, end: Date)?
            if state.startedAt != 0, Self.elapsedMs(from: state.startedAt, to: now) >= windowMs, !state.groups.isEmpty {
                closed = (state.groups, Self.elapsedMs(from: state.startedAt, to: now), wall())
                state.groups = [:]
                state.startedAt = 0
            }
            if state.startedAt == 0 { state.startedAt = max(now, 1) }
            // A new group past the limit is dropped, not merged into another: a count under a
            // wrong key would be worse than a missing one.
            guard state.groups[key] != nil || state.groups.count < Self.groupLimit else { return closed }
            change(&state.groups[key, default: Totals()])
            return closed
        }
    }

    private static func elapsedMs(from start: UInt64, to end: UInt64) -> Int {
        end >= start ? Int(min((end - start) / 1_000_000, UInt64(Int32.max))) : 0
    }

    private func submit(_ closed: (groups: [Group: Totals], windowMs: Int, end: Date)) {
        for (group, totals) in closed.groups.sorted(by: { ($0.key.surface.rawValue, $0.key.op) < ($1.key.surface.rawValue, $1.key.op) }) {
            uplink.submit(Self.record(group, totals, windowMs: closed.windowMs, end: closed.end))
        }
    }

    // MARK: Mapping to the catalog

    static let transports: Set<String> = ["wireguard", "webrtc", "tailscale", "websocket", "unknown"]
    static let paths: Set<String> = ["direct", "lan", "tailnet", "turn", "turn_tls", "relay", "unknown"]
    static let networks: Set<String> = ["wifi", "cellular", "other", "none"]

    static func group(_ surface: LatencySurface, _ op: String, _ context: LatencyContext) -> Group {
        Group(surface: surface, op: op, transport: context.transport.flatMap { transports.contains($0) ? $0 : nil } ?? "unknown",
              path: context.path.flatMap { paths.contains($0) ? $0 : nil } ?? "unknown",
              network: context.network.flatMap { networks.contains($0) ? $0 : nil }, foreground: context.appForeground)
    }

    static func record(_ group: Group, _ totals: Totals, windowMs: Int, end: Date) -> TelemetryRecord {
        var fields: [String: TelemetryRecord.Field] = [
            "surface": .code(group.surface.rawValue),
            "op": .safeCode(group.op),
            "transport": .code(group.transport),
            "path": .code(group.path),
            "app_foreground": .flag(group.foreground),
        ]
        if let network = group.network { fields["network"] = .code(network) }
        switch group.surface {
        case .streamStart, .streamFrameAge, .streamQuality:
            // The op of a stream surface is the stream kind.
            if StreamKind(rawValue: group.op) != nil { fields["stream_kind"] = .code(group.op) }
        default: break
        }
        if !totals.histogram.isEmpty { fields["latency_ms"] = .histogram(totals.histogram) }
        let timeouts = totals.timeout + totals.extraTimeouts
        let samples = totals.ok + totals.fail + timeouts
        if samples > 0 {
            fields["count"] = .number(samples)
            fields["ok_count"] = .number(totals.ok)
            fields["fail_count"] = .number(totals.fail)
            fields["timeout_count"] = .number(timeouts)
        }
        func put(_ key: String, _ value: Double?) { if let value { fields[key] = .number(value) } }
        put("bytes", totals.bytes)
        put("freeze_count", totals.freezeCount)
        put("freeze_ms", totals.freezeMs)
        put("dropped_frames", totals.droppedFrames)
        put("decoded_fps_p50", totals.fpsP50.map { min($0, 240) })
        put("bitrate_kbps_p50", totals.bitrateP50)
        put("input_count", totals.inputCount)
        put("output_count", totals.outputCount)
        put("dropped_bytes", totals.droppedBytes)
        put("max_queue_bytes", totals.maxQueueBytes)
        return TelemetryRecord(kind: .latencyWindow, at: end, windowMs: windowMs, fields: fields)
    }
}
