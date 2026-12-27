public import Foundation
#if canImport(os)
import os
#endif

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
        case streamQuality = "stream_quality"
        /// Counters only: what a link to a Mac measured about itself (``LinkQuality``).
        case linkQuality = "link_quality"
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

    /// What a link to a Mac counted about itself (surface `link_quality`; the catalog's `probe_*`,
    /// `repair_*`, `held_*`, `peak_*` and `drop_*` keys; docs/OBSERVABILITY.md, "What the link lane
    /// feeds it"). Windows add every count and keep the largest peak; a count of zero is not sent.
    public struct LinkQuality: Sendable, Equatable {
        /// The app's probes: begun, late enough to ask on the input lane too, answered there while
        /// the main stream was silent.
        public var probeCount: Double
        public var probeLateCount: Double
        public var probeLaneCount: Double
        /// Loss repair on the tunnel: times it turned on, datagrams it rebuilt.
        public var repairOnCount: Double
        public var repairRebuiltCount: Double
        /// Time the link's main stream wrote with a backlog behind it, and the bytes it took then.
        public var heldMs: Double
        public var heldBytes: Double
        /// The best single second each way, in bytes.
        public var peakUpBytes: Double
        public var peakDownBytes: Double
        /// Links that dropped; those with a transfer in flight; those within 5 s of a failed probe.
        public var dropCount: Double
        public var dropBusyCount: Double
        public var dropProbeCount: Double

        public init(probeCount: Double = 0, probeLateCount: Double = 0, probeLaneCount: Double = 0,
                    repairOnCount: Double = 0, repairRebuiltCount: Double = 0, heldMs: Double = 0, heldBytes: Double = 0,
                    peakUpBytes: Double = 0, peakDownBytes: Double = 0, dropCount: Double = 0, dropBusyCount: Double = 0,
                    dropProbeCount: Double = 0) {
            self.probeCount = probeCount
            self.probeLateCount = probeLateCount
            self.probeLaneCount = probeLaneCount
            self.repairOnCount = repairOnCount
            self.repairRebuiltCount = repairRebuiltCount
            self.heldMs = heldMs
            self.heldBytes = heldBytes
            self.peakUpBytes = peakUpBytes
            self.peakDownBytes = peakDownBytes
            self.dropCount = dropCount
            self.dropBusyCount = dropBusyCount
            self.dropProbeCount = dropProbeCount
        }

        /// Whether there is nothing to send.
        public var isEmpty: Bool { self == LinkQuality() }

        mutating func merge(_ other: LinkQuality) {
            probeCount += other.probeCount
            probeLateCount += other.probeLateCount
            probeLaneCount += other.probeLaneCount
            repairOnCount += other.repairOnCount
            repairRebuiltCount += other.repairRebuiltCount
            heldMs += other.heldMs
            heldBytes += other.heldBytes
            peakUpBytes = max(peakUpBytes, other.peakUpBytes)
            peakDownBytes = max(peakDownBytes, other.peakDownBytes)
            dropCount += other.dropCount
            dropBusyCount += other.dropBusyCount
            dropProbeCount += other.dropProbeCount
        }

        /// The catalog's `max` for a count, a duration and a byte amount: a value above it is sent
        /// at it, since the service refuses a whole record for one number out of range.
        static let maxCount: Double = 1_000_000
        static let maxMs: Double = 86_400_000
        static let maxBytes: Double = 1_000_000_000_000

        /// The catalog's key for each count, in a fixed order, each within its `max`.
        var fields: [(String, Double)] {
            func count(_ value: Double) -> Double { min(max(value, 0), Self.maxCount) }
            func bytes(_ value: Double) -> Double { min(max(value, 0), Self.maxBytes) }
            return [("probe_count", count(probeCount)), ("probe_late_count", count(probeLateCount)), ("probe_lane_count", count(probeLaneCount)),
                    ("repair_on_count", count(repairOnCount)), ("repair_rebuilt_count", count(repairRebuiltCount)),
                    ("held_ms", min(max(heldMs, 0), Self.maxMs)), ("held_bytes", bytes(heldBytes)),
                    ("peak_up_bytes", bytes(peakUpBytes)), ("peak_down_bytes", bytes(peakDownBytes)),
                    ("drop_count", count(dropCount)), ("drop_busy_count", count(dropBusyCount)), ("drop_probe_count", count(dropProbeCount))]
        }
    }

    /// What a surface adds to its window beside the histogram: bytes moved, a stream's quality, the
    /// terminal's input and output counts (the catalog's `bytes`, `freeze_*`, `dropped_frames`,
    /// `decoded_fps_p50`, `bitrate_kbps_p50`, `input_count`, `output_count`, `dropped_bytes` and
    /// `max_queue_bytes`), and a link's own counts (``LinkQuality``). Windows add the counts, keep the
    /// newest p50 and the largest maximum.
    public struct Counters: Sendable, Equatable {
        public var bytes: Double?
        /// Operations that timed out with no duration to record (a key that never got output); added to `timeout_count`.
        public var timeoutCount: Double?
        public var freezeCount: Double?
        public var freezeMs: Double?
        public var droppedFrames: Double?
        public var decodedFpsP50: Double?
        public var bitrateKbpsP50: Double?
        public var inputCount: Double?
        public var outputCount: Double?
        public var droppedBytes: Double?
        public var maxQueueBytes: Double?
        /// A link's own counts (surface `link_quality`).
        public var link: LinkQuality?

        public init(bytes: Double? = nil, timeoutCount: Double? = nil, freezeCount: Double? = nil, freezeMs: Double? = nil,
                    droppedFrames: Double? = nil, decodedFpsP50: Double? = nil, bitrateKbpsP50: Double? = nil,
                    inputCount: Double? = nil, outputCount: Double? = nil, droppedBytes: Double? = nil,
                    maxQueueBytes: Double? = nil, link: LinkQuality? = nil) {
            self.bytes = bytes
            self.timeoutCount = timeoutCount
            self.freezeCount = freezeCount
            self.freezeMs = freezeMs
            self.droppedFrames = droppedFrames
            self.decodedFpsP50 = decodedFpsP50
            self.bitrateKbpsP50 = bitrateKbpsP50
            self.inputCount = inputCount
            self.outputCount = outputCount
            self.droppedBytes = droppedBytes
            self.maxQueueBytes = maxQueueBytes
            self.link = link
        }

        /// Whether any counter is set (a timeout count of 0 is not).
        var isEmpty: Bool { self == Counters() }

        mutating func merge(_ other: Counters) {
            func add(_ value: Double?, _ target: inout Double?) { if let value { target = (target ?? 0) + value } }
            add(other.bytes, &bytes)
            add(other.freezeCount, &freezeCount)
            add(other.freezeMs, &freezeMs)
            add(other.droppedFrames, &droppedFrames)
            add(other.inputCount, &inputCount)
            add(other.outputCount, &outputCount)
            add(other.droppedBytes, &droppedBytes)
            if let value = other.decodedFpsP50 { decodedFpsP50 = value }
            if let value = other.bitrateKbpsP50 { bitrateKbpsP50 = value }
            if let value = other.maxQueueBytes { maxQueueBytes = max(maxQueueBytes ?? 0, value) }
            if let value = other.link {
                var merged = link ?? LinkQuality()
                merged.merge(value)
                link = merged
            }
        }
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
        var counters = Counters()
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

    /// Whether the app is in front, on the recorder's clock.
    public var isForeground: Bool { clock.isForeground }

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
        record(surface: surface, op: op, ms: ms, outcome: outcome, context: context, keepsAcrossSuspension: false)
    }

    /// Records a duration measured on the wall clock, which is meaningful whatever the app did in
    /// between (a push's delivery to its opening: the app is usually suspended when the person taps).
    /// It is kept under the app's state now (`app_foreground`), never dropped for spanning a suspension.
    public func recordAcrossSuspension(surface: Surface, op: String, ms: Double, outcome: Outcome = .ok, context: Context = .none) {
        record(surface: surface, op: op, ms: ms, outcome: outcome, context: context, keepsAcrossSuspension: true)
    }

    private func record(surface: Surface, op: String, ms: Double, outcome: Outcome, context: Context, keepsAcrossSuspension: Bool) {
        guard ms.isFinite, ms >= 0 else { return }
        let (scope, elapsed) = clock.sample(durationMs: ms)
        let appForeground = keepsAcrossSuspension && scope == .spansSuspension ? clock.isForeground : scope == .foreground
        let due: Bool = state.withLock { state in
            guard scope != .spansSuspension || keepsAcrossSuspension else {
                state.droppedSuspended &+= 1
                return false
            }
            var key = Key(surface: surface, op: op, context: context, appForeground: appForeground)
            if key.context.network == nil { key.context.network = state.network }
            state.buckets[key, default: Bucket()].add(ms, outcome)
            if state.windowStart == nil { state.windowStart = elapsed }
            return elapsed - (state.windowStart ?? elapsed) >= Self.windowSeconds
        }
        if due { flush() }
    }

    /// Adds `counters` to the window of this surface, op and context, beside its histogram (bytes
    /// of a transfer, a stream's freezes). Dropped while the app is in the background: nothing a
    /// person watches runs there.
    public func record(surface: Surface, op: String, context: Context = .none, counters: Counters) {
        let (foreground, elapsed) = (clock.isForeground, clock.foregroundElapsed())
        guard foreground else { return }
        let due: Bool = state.withLock { state in
            var key = Key(surface: surface, op: op, context: context, appForeground: true)
            if key.context.network == nil { key.context.network = state.network }
            state.buckets[key, default: Bucket()].add(counters)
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
        for (key, bucket) in buckets where bucket.total > 0 || !bucket.counters.isEmpty {
            submit(Self.record(key, bucket, at: at, windowMs: windowMs))
        }
    }

    static func record(_ key: Key, _ bucket: Bucket, at: Date, windowMs: Int) -> TelemetryRecord {
        var fields: [String: TelemetryRecord.Field] = [
            "surface": .code(key.surface.rawValue),
            "op": .safeCode(key.op),
            "app_foreground": .flag(key.appForeground),
        ]
        // A key that only carries counters (a stream's quality) has no samples to count.
        let timeouts = Double(bucket.timeout)
        let total = Double(bucket.total)
        if total > 0 || !bucket.histogram.isEmpty {
            fields["latency_ms"] = .histogram(bucket.histogram)
            fields["count"] = .number(total)
            fields["ok_count"] = .number(Double(bucket.ok))
            fields["fail_count"] = .number(Double(bucket.fail))
            fields["timeout_count"] = .number(timeouts)
        }
        func put(_ key: String, _ value: Double?) { if let value { fields[key] = .number(value) } }
        put("bytes", bucket.counters.bytes)
        put("freeze_count", bucket.counters.freezeCount)
        put("freeze_ms", bucket.counters.freezeMs)
        put("dropped_frames", bucket.counters.droppedFrames)
        put("decoded_fps_p50", bucket.counters.decodedFpsP50.map { min($0, 240) })
        put("bitrate_kbps_p50", bucket.counters.bitrateKbpsP50)
        put("input_count", bucket.counters.inputCount)
        put("output_count", bucket.counters.outputCount)
        put("dropped_bytes", bucket.counters.droppedBytes)
        put("max_queue_bytes", bucket.counters.maxQueueBytes)
        for (key, value) in bucket.counters.link?.fields ?? [] where value > 0 { fields[key] = .number(value) }
        if let value = key.context.transport { fields["transport"] = .code(value.rawValue) }
        if let value = key.context.path { fields["path"] = .code(value.rawValue) }
        if let value = key.context.network { fields["network"] = .code(value.rawValue) }
        if let value = key.context.population { fields["population"] = .code(value.rawValue) }
        if let value = key.context.streamKind { fields["stream_kind"] = .code(value.rawValue) }
        return TelemetryRecord(kind: .latencyWindow, at: at, windowMs: windowMs, fields: fields)
    }
}

extension LatencyRecorder.Bucket {
    mutating func add(_ counters: LatencyRecorder.Counters) {
        var counters = counters
        // Timeouts with no duration to record count as timeouts, beside the ones that had one.
        if let timeouts = counters.timeoutCount {
            timeout &+= UInt32(clamping: Int(max(0, timeouts)))
            counters.timeoutCount = nil
        }
        self.counters.merge(counters)
    }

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
