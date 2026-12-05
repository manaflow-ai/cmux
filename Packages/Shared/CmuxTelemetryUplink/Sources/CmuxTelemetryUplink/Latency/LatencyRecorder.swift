import Foundation
import os

/// Accumulates latency samples into mergeable histograms, one per key, and sends one
/// `latency_window` record per key per window (docs/OBSERVABILITY.md, "LatencyRecorder").
///
/// `record` is the only call a surface makes. It takes a lock, bumps a counter in an array that
/// already exists for the key, and returns: no I/O, no timer, no allocation after the first sample
/// of a key. A window closes after 15 minutes of foreground time (checked on the next sample, so
/// nothing runs on a timer) and when the app enters the background; a key with no samples sends
/// nothing.
///
/// A duration that spans an app suspension is not latency anyone waited on, so it is dropped
/// (``droppedSuspendedCount``); one measured wholly in the background is kept under
/// `app_foreground = false`, never mixed into the foreground histogram.
public final class LatencyRecorder: Sendable {
    /// The process's recorder: it submits to ``TelemetryUplink/shared`` and follows ``ForegroundClock/shared``.
    public static let shared = LatencyRecorder(clock: .shared, submit: { TelemetryUplink.shared.submit($0) }, observesClock: true)

    /// Foreground time a window covers before it closes.
    public static let windowSeconds: TimeInterval = 15 * 60

    /// What a sample measures: the `surface` codes of the `latency_window` catalog
    /// (`cmux-next-ios/contract/telemetry/latency_window.json`).
    public enum Surface: String, Sendable, CaseIterable, Hashable {
        case linkRTT = "link_rtt"
        case dial
        case ttu
        case rpc
        case terminalEcho = "terminal_echo"
        case terminalVisible = "terminal_visible"
        case terminalRender = "terminal_render"
        case streamStart = "stream_start"
        case streamFrameAge = "stream_frame_age"
        case upload
        case download
        case pushOpen = "push_open"
    }

    /// How the thing measured ended. The duration of a failure or timeout is not latency: only
    /// `ok` samples enter the histogram, the three outcomes are counted.
    public enum Outcome: Sendable, Hashable {
        case ok, fail, timeout
    }

    public enum Transport: String, Sendable, Hashable, CaseIterable {
        case wireguard, webrtc, tailscale, websocket, unknown
    }

    public enum Path: String, Sendable, Hashable, CaseIterable {
        case direct, lan, tailnet, turn, relay, unknown
        case turnTLS = "turn_tls"
    }

    public enum Network: String, Sendable, Hashable, CaseIterable {
        case wifi, cellular, other, none
    }

    /// Which opening a `ttu` sample belongs to; never mix them in one percentile.
    public enum Population: String, Sendable, Hashable, CaseIterable {
        case cold, warm, foreground, reconnect
    }

    public enum StreamKind: String, Sendable, Hashable, CaseIterable {
        case browser, gui, simulator
    }

    /// What a sample is keyed by besides surface and op. Everything is optional; `network` is
    /// filled from the phone's current network when the caller leaves it nil.
    public struct Context: Sendable, Hashable {
        public var transport: Transport?
        public var path: Path?
        public var network: Network?
        public var population: Population?
        public var streamKind: StreamKind?

        public init(transport: Transport? = nil, path: Path? = nil, network: Network? = nil,
                    population: Population? = nil, streamKind: StreamKind? = nil) {
            self.transport = transport
            self.path = path
            self.network = network
            self.population = population
            self.streamKind = streamKind
        }

        public static let none = Context()
    }

    struct Key: Hashable, Sendable {
        var surface: Surface
        var op: String
        var context: Context
        var appForeground: Bool
    }

    struct Bucket: Sendable {
        var histogram = LogHistogram()
        var ok: UInt32 = 0
        var fail: UInt32 = 0
        var timeout: UInt32 = 0
        var total: Int { Int(ok) + Int(fail) + Int(timeout) }
    }

    private struct State {
        var buckets: [Key: Bucket] = [:]
        /// ``ForegroundClock/foregroundElapsed()`` when the first sample of the window arrived.
        var windowStart: TimeInterval?
        var network: Network?
        var droppedSuspended = 0
    }

    private let clock: ForegroundClock
    private let submit: @Sendable (TelemetryRecord) -> Void
    // lint:allow lock - record() is synchronous from any thread; the region bumps one counter, never I/O.
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// A recorder over `clock` that hands finished windows to `submit`. `observesClock` flushes it
    /// when `clock` enters the background (the process's recorder does; so does a test that
    /// scripts the clock).
    public init(clock: ForegroundClock, submit: @escaping @Sendable (TelemetryRecord) -> Void, observesClock: Bool = true) {
        self.clock = clock
        self.submit = submit
        if observesClock {
            clock.addObserver { [weak self] foreground in
                if !foreground { self?.flush() }
            }
        }
    }

    /// Seconds now on the recorder's clock: take it when the work starts, pass it as `since`.
    public func now() -> TimeInterval { clock.now() }

    /// The phone's current network, applied to samples whose context names none. Set by
    /// ``TelemetryLifecycle``; nil until known.
    public var network: Network? {
        get { state.withLock { $0.network } }
        set { state.withLock { $0.network = newValue } }
    }

    /// Samples dropped because they spanned a suspension (for tests and diagnostics).
    public var droppedSuspendedCount: Int { state.withLock { $0.droppedSuspended } }

    /// Records one sample of `ms` milliseconds that ended now.
    ///
    /// - Parameters:
    ///   - op: a short snake_case word naming the operation (`probe`, `signaling`, `usable`); anything
    ///     else is sent as `other`.
    ///   - ms: how long it took, measured on a monotonic clock (not wall time).
    ///   - outcome: only `ok` durations enter the histogram; `fail` and `timeout` are counted.
    public func record(surface: Surface, op: String, ms: Double, outcome: Outcome = .ok, context: Context = .none) {
        guard ms.isFinite, ms >= 0 else { return }
        let (scope, elapsed) = clock.sample(durationMs: ms)
        let due: Bool = state.withLock { state in
            guard scope != .spansSuspension else {
                state.droppedSuspended &+= 1
                return false
            }
            var key = Key(surface: surface, op: op, context: context, appForeground: scope == .foreground)
            if key.context.network == nil { key.context.network = state.network }
            state.buckets[key, default: Bucket()].add(ms, outcome)
            if state.windowStart == nil { state.windowStart = elapsed }
            return elapsed - (state.windowStart ?? elapsed) >= Self.windowSeconds
        }
        if due { flush() }
    }

    /// Records the time since `start` (``now()``) as one sample.
    public func record(surface: Surface, op: String, since start: TimeInterval, outcome: Outcome = .ok, context: Context = .none) {
        record(surface: surface, op: op, ms: (clock.now() - start) * 1000, outcome: outcome, context: context)
    }

    /// Sends every key's window now and starts a new one. A key with no samples sends nothing.
    public func flush() {
        let elapsed = clock.foregroundElapsed()
        let (buckets, windowMs) = state.withLock { state -> ([Key: Bucket], Int) in
            let windowMs = Int(max(0, elapsed - (state.windowStart ?? elapsed)) * 1000)
            defer {
                state.buckets.removeAll(keepingCapacity: true)
                state.windowStart = nil
            }
            return (state.buckets, windowMs)
        }
        let at = Date()
        for (key, bucket) in buckets where bucket.total > 0 {
            submit(Self.record(key, bucket, at: at, windowMs: windowMs))
        }
    }

    static func record(_ key: Key, _ bucket: Bucket, at: Date, windowMs: Int) -> TelemetryRecord {
        var fields: [String: TelemetryRecord.Field] = [
            "surface": .code(key.surface.rawValue),
            "op": .safeCode(key.op),
            "latency_ms": .histogram(bucket.histogram),
            "count": .number(Double(bucket.total)),
            "ok_count": .number(Double(bucket.ok)),
            "fail_count": .number(Double(bucket.fail)),
            "timeout_count": .number(Double(bucket.timeout)),
            "app_foreground": .flag(key.appForeground),
        ]
        if let value = key.context.transport { fields["transport"] = .code(value.rawValue) }
        if let value = key.context.path { fields["path"] = .code(value.rawValue) }
        if let value = key.context.network { fields["network"] = .code(value.rawValue) }
        if let value = key.context.population { fields["population"] = .code(value.rawValue) }
        if let value = key.context.streamKind { fields["stream_kind"] = .code(value.rawValue) }
        return TelemetryRecord(kind: .latencyWindow, at: at, windowMs: windowMs, fields: fields)
    }
}

extension LatencyRecorder.Bucket {
    mutating func add(_ ms: Double, _ outcome: LatencyRecorder.Outcome) {
        switch outcome {
        case .ok:
            ok &+= 1
            histogram.record(ms)
        case .fail: fail &+= 1
        case .timeout: timeout &+= 1
        }
    }
}
