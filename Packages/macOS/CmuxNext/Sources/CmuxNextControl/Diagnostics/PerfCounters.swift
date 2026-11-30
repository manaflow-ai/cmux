import CmuxNextCompat
public import CmuxNextSettings
public import CmuxNextSignposts
import Darwin
import Dispatch

/// Always-on, near-zero-cost counters of where the app's frames, CPU and RAM go, kept for the last hour:
/// `perf.counters` (Leo, 2026-11-30: "we should be able to keep having opt in logs and whatever and have good
/// tools (hell even have cmux doctor or some shit) output useful logs and timing measurements and be able to
/// see where our frames and cpu/ram go").
///
/// Every ``interval`` (10 s) a utility-QoS timer, never the main thread, reads what the app already counts and
/// appends one window's deltas to a ring of ``capacity`` windows (360: one hour):
///
/// - the main thread: its CPU time against the wall time (its busy share), its longest work gap (the longest
///   stall), gaps over 8.3 ms and over 16.7 ms (frames a 120 Hz and a 60 Hz display missed), run-loop wakes,
///   and stalls past the watchdog's threshold (``MainThreadWatchdog``);
/// - each catalog pass that ended in the window (``SignpostTally``): its count, total and longest, so
///   `stall.sidebar_rows` is the sidebar rows pass's share with no dSYM;
/// - each process of the app (the app, its Chromium helpers, the cmux-tui daemon and terminal hosts): CPU
///   time, wakeups and resident footprint.
///
/// The ring holds raw deltas only; shares, rates and rankings are the reader's (`cmux app perf doctor`, Rust).
/// Off the main thread it costs one timer fire per 10 s (2 s leeway) and a few system calls per process;
/// on the main thread nothing beyond the signpost tally's adds. Nothing leaves the Mac.
///
/// ```swift
/// let counters = PerfCounters(sources: .init(watchdog: watchdog, processes: { AppProcesses.counted() }))
/// counters.start()
/// let reply = counters.json(since: 0) // {"interval_s": 10, "samples": [...], "current": {...}}
/// ```
public final class PerfCounters: Sendable {
    /// One process's usage, as the sampler reads it (cumulative since the process started).
    public struct Process: Sendable, Equatable {
        public var pid: Int32
        /// `app`, `cef-renderer`, `daemon`, `terminal-host`...
        public var kind: String
        public var name: String
        public var cpuNanos: UInt64
        public var wakeups: UInt64
        public var footprintBytes: UInt64

        public init(pid: Int32, kind: String, name: String, cpuNanos: UInt64, wakeups: UInt64, footprintBytes: UInt64) {
            self.pid = pid
            self.kind = kind
            self.name = name
            self.cpuNanos = cpuNanos
            self.wakeups = wakeups
            self.footprintBytes = footprintBytes
        }
    }

    /// Where the sampler reads (tests pass their own).
    public struct Sources: Sendable {
        /// `CLOCK_UPTIME_RAW` nanoseconds.
        public var now: @Sendable () -> UInt64
        /// The main thread's cumulative CPU time (nanoseconds), nil when unread.
        public var mainCPUNanos: @Sendable () -> UInt64?
        /// The longest main-thread gap since the previous call (it starts over).
        public var takeGapMaxNanos: @Sendable () -> UInt64
        /// Cumulative gaps over 16.7 ms and over 8.3 ms.
        public var gapCounts: @Sendable () -> (over60Hz: UInt64, over120Hz: UInt64)
        public var mainWakes: @Sendable () -> UInt64
        /// Cumulative stalls past the watchdog's threshold, and their total length (nanoseconds).
        public var stalls: @Sendable () -> (count: UInt64, totalNanos: UInt64)
        /// The pass tally (``SignpostTally/drainMax()``).
        public var passes: @Sendable () -> [SignpostName: SignpostTally.Entry]
        public var processes: @Sendable () -> [Process]

        public init(now: @escaping @Sendable () -> UInt64, mainCPUNanos: @escaping @Sendable () -> UInt64?,
                    takeGapMaxNanos: @escaping @Sendable () -> UInt64,
                    gapCounts: @escaping @Sendable () -> (over60Hz: UInt64, over120Hz: UInt64),
                    mainWakes: @escaping @Sendable () -> UInt64, stalls: @escaping @Sendable () -> (count: UInt64, totalNanos: UInt64),
                    passes: @escaping @Sendable () -> [SignpostName: SignpostTally.Entry],
                    processes: @escaping @Sendable () -> [Process]) {
            self.now = now
            self.mainCPUNanos = mainCPUNanos
            self.takeGapMaxNanos = takeGapMaxNanos
            self.gapCounts = gapCounts
            self.mainWakes = mainWakes
            self.stalls = stalls
            self.passes = passes
            self.processes = processes
        }

        /// The app's sources: `watchdog`'s main-thread counters, the shared signpost tally, and `processes`.
        public init(watchdog: MainThreadWatchdog, tally: SignpostTally = .shared, processes: @escaping @Sendable () -> [Process]) {
            self.init(
                now: { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
                mainCPUNanos: { watchdog.busy.mainThreadCPUNanos() },
                takeGapMaxNanos: { watchdog.takeWindowGapMaxNanos() },
                gapCounts: { let counts = watchdog.lifetimeGapCounts; return (counts.over60HzFrame, counts.over120HzFrame) },
                mainWakes: { watchdog.mainRunLoopWakes },
                stalls: {
                    let summary = watchdog.log.summary
                    return (UInt64(summary.count), UInt64(clamping: Int64(summary.totalDuration.fractionalMilliseconds * 1e6)))
                },
                passes: { tally.drainMax() },
                processes: processes)
        }
    }

    /// What the sampler read last: the base of the next window's deltas.
    struct Reading: Sendable {
        var at: UInt64
        /// The longest main-thread gap since the previous reading.
        var gapMax: UInt64
        var mainCPUNanos: UInt64?
        var gaps: (over60Hz: UInt64, over120Hz: UInt64)
        var mainWakes: UInt64
        var stalls: (count: UInt64, totalNanos: UInt64)
        var passes: [SignpostName: SignpostTally.Entry]
        var processes: [Int32: Process]
    }

    /// One window's deltas.
    public struct Sample: Sendable, Equatable {
        public struct Pass: Sendable, Equatable {
            public var count: UInt64
            public var totalNanos: UInt64
            public var maxNanos: UInt64
        }

        public struct ProcessDelta: Sendable, Equatable {
            public var pid: Int32
            public var kind: String
            public var name: String
            public var cpuNanos: UInt64
            public var wakeups: UInt64
            public var footprintBytes: UInt64
        }

        /// The ring's running number for this window (1 is the first since launch).
        public var sequence: UInt64
        public var startNanos: UInt64
        public var wallNanos: UInt64
        /// Nil when the main thread's CPU time could not be read.
        public var mainCPUNanos: UInt64?
        public var longestGapNanos: UInt64
        public var gapsOver60Hz: UInt64
        public var gapsOver120Hz: UInt64
        public var mainWakes: UInt64
        public var stalls: UInt64
        public var stallNanos: UInt64
        public var passes: [String: Pass]
        public var processes: [ProcessDelta]
    }

    struct State: Sendable {
        var last: Reading?
        var samples: [Sample] = []
        var head = 0
        var sequence: UInt64 = 0
    }

    public static let method = "perf.counters"
    /// The window: 10 s.
    public static let interval: Duration = .seconds(10)
    /// One hour of windows.
    public static let capacity = 360

    private let sources: Sources
    private let capacity: Int
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "cmux.perf.counters", qos: .utility)
    // crash-allow: the timer is made once in start() and read or cancelled only on `queue` and in stop(); DispatchSource is thread-safe.
    nonisolated(unsafe) private var timer: DispatchSourceTimer?
    private let timerLock = Mutex(())

    public init(sources: Sources, capacity: Int = PerfCounters.capacity) {
        self.sources = sources
        self.capacity = max(1, capacity)
    }

    /// Starts sampling every ``interval`` (no effect when started). The first read is the base: windows start then.
    public func start() {
        timerLock.withLock { _ in
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            let nanos = Int(Self.interval.components.seconds) * 1_000_000_000
            source.schedule(deadline: .now(), repeating: .nanoseconds(nanos), leeway: .seconds(2))
            source.setEventHandler { [weak self] in self?.sample() }
            timer = source
            source.resume()
        }
    }

    public func stop() {
        timerLock.withLock { _ in
            timer?.cancel()
            timer = nil
        }
    }

    deinit { timer?.cancel() }

    /// Reads every source and appends the window since the previous read (the first read appends nothing).
    func sample() {
        let reading = read()
        state.withLock { state in
            defer { state.last = reading }
            guard let last = state.last else { return }
            state.sequence += 1
            let sample = Self.delta(from: last, to: reading, sequence: state.sequence)
            if state.samples.count < capacity {
                state.samples.append(sample)
            } else {
                state.samples[state.head] = sample
                state.head = (state.head + 1) % capacity
            }
        }
    }

    private func read() -> Reading {
        let processes = sources.processes()
        return Reading(at: sources.now(), gapMax: sources.takeGapMaxNanos(), mainCPUNanos: sources.mainCPUNanos(), gaps: sources.gapCounts(), mainWakes: sources.mainWakes(),
                       stalls: sources.stalls(), passes: sources.passes(),
                       processes: Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The window between two readings. A counter that went down (a process's pid reused) counts from zero.
    static func delta(from last: Reading, to now: Reading, sequence: UInt64) -> Sample {
        var passes: [String: Sample.Pass] = [:]
        for (name, entry) in now.passes {
            let before = last.passes[name] ?? SignpostTally.Entry()
            let count = minus(entry.count, before.count)
            guard count > 0 else { continue }
            passes[name.description] = Sample.Pass(count: count, totalNanos: minus(entry.totalNanos, before.totalNanos),
                                                   maxNanos: entry.maxNanos)
        }
        let processes = now.processes.values.sorted { $0.pid < $1.pid }.map { process -> Sample.ProcessDelta in
            let before = last.processes[process.pid]
            return Sample.ProcessDelta(pid: process.pid, kind: process.kind, name: process.name,
                                       cpuNanos: minus(process.cpuNanos, before?.cpuNanos ?? 0),
                                       wakeups: minus(process.wakeups, before?.wakeups ?? 0),
                                       footprintBytes: process.footprintBytes)
        }
        var mainCPU: UInt64?
        if let a = last.mainCPUNanos, let b = now.mainCPUNanos { mainCPU = minus(b, a) }
        return Sample(sequence: sequence, startNanos: last.at, wallNanos: minus(now.at, last.at), mainCPUNanos: mainCPU,
                      longestGapNanos: now.gapMax,
                      gapsOver60Hz: minus(now.gaps.over60Hz, last.gaps.over60Hz),
                      gapsOver120Hz: minus(now.gaps.over120Hz, last.gaps.over120Hz),
                      mainWakes: minus(now.mainWakes, last.mainWakes), stalls: minus(now.stalls.count, last.stalls.count),
                      stallNanos: minus(now.stalls.totalNanos, last.stalls.totalNanos), passes: passes, processes: processes)
    }

    private static func minus(_ a: UInt64, _ b: UInt64) -> UInt64 { a >= b ? a - b : a }

    /// The windows after `sequence`, oldest first.
    public func samples(after sequence: UInt64 = 0) -> [Sample] {
        state.withLock { state in
            let ordered = Array(state.samples[state.head...]) + Array(state.samples[..<state.head])
            return ordered.filter { $0.sequence > sequence }
        }
    }

    /// `perf.counters`: `{"since": N}` gives the windows after sequence N (default: all kept). Answers
    /// `{"interval_s", "capacity", "samples": [...]}`, oldest first. Any thread; no `perf.probes.enable` needed.
    public func json(_ params: [String: JSONValue]) throws -> JSONValue {
        var since: UInt64 = 0
        if let value = params["since"] {
            guard let number = value.doubleValue, number >= 0, let whole = UInt64(exactly: number) else {
                throw ControlError.invalidParams("since must be a whole number at least 0")
            }
            since = whole
        }
        return [
            "interval_s": .number(Double(Self.interval.components.seconds)),
            "capacity": JSONValue(capacity),
            "samples": .array(samples(after: since).map(\.json)),
        ]
    }

    public func methods() -> [ControlMethod] {
        [.snapshot(Self.method) { [self] call in try json(call.params) }]
    }
}

extension PerfCounters.Sample {
    private static func ms(_ nanos: UInt64) -> JSONValue { .number((Double(nanos) / 1e3).rounded() / 1e3) }

    public var json: JSONValue {
        var passes: [String: JSONValue] = [:]
        for (name, pass) in self.passes {
            passes[name] = ["count": JSONValue(Int(clamping: pass.count)), "total_ms": Self.ms(pass.totalNanos), "max_ms": Self.ms(pass.maxNanos)]
        }
        return [
            "seq": JSONValue(Int(clamping: sequence)),
            "start_uptime_s": .number(Double(startNanos) / 1e9),
            "wall_ms": Self.ms(wallNanos),
            "main_cpu_ms": mainCPUNanos.map(Self.ms) ?? .null,
            "main_longest_gap_ms": Self.ms(longestGapNanos),
            "main_gaps_over_8_3ms": JSONValue(Int(clamping: gapsOver120Hz)),
            "main_gaps_over_16_7ms": JSONValue(Int(clamping: gapsOver60Hz)),
            "main_wakes": JSONValue(Int(clamping: mainWakes)),
            "stalls": JSONValue(Int(clamping: stalls)),
            "stall_ms": Self.ms(stallNanos),
            "passes": .object(passes),
            "processes": .array(processes.map { process in
                [
                    "pid": JSONValue(Int(process.pid)), "kind": .string(process.kind), "name": .string(process.name),
                    "cpu_ms": Self.ms(process.cpuNanos), "wakeups": JSONValue(Int(clamping: process.wakeups)),
                    "footprint_mb": .number((Double(process.footprintBytes) / 1_048_576 * 10).rounded() / 10),
                ]
            }),
        ]
    }
}
