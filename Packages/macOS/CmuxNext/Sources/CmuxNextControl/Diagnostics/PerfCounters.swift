import CmuxNextCompat
public import CmuxNextSettings
public import CmuxNextSignposts
import Darwin
import Dispatch
public import CmuxNextWakeups

/// Always-on, near-zero-cost counters of where the app's frames, CPU and RAM go, kept for the last hour:
/// `perf.counters` (Leo, 2026-11-30: "we should be able to keep having opt in logs and whatever and have good
/// tools (hell even have cmux doctor or some shit) output useful logs and timing measurements and be able to
/// see where our frames and cpu/ram go").
///
/// A window opens on a main run-loop wake (``noteAwake()``: two atomics, from ``MainThreadWatchdog``'s heartbeat)
/// and ends at one ``DemandTimer`` deadline ``window`` later (10 s, or earlier on a wake that already happened);
/// the next opens only if the app woke meanwhile, as ``BusyWatchdog``'s windows do, so an idle app takes no wake
/// from it. At each edge a utility queue, never the main thread, reads what the app already counts and appends the
/// deltas since the previous read to a ring of ``capacity`` windows (360: an hour of busy time); the first window
/// after an idle stretch spans it. Per window:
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
/// Cost: on the main thread two relaxed atomics per wake and the signpost tally's adds; off it, a few system calls
/// per process per 10 s of awake time. Nothing leaves the Mac.
///
/// ```swift
/// watchdog.perf.setProcessSource { AppProcesses.counted() }
/// router.register(watchdog.perf.methods())
/// let reply = try watchdog.perf.json(["since": 0]) // {"window_s": 10, "capacity": 360, "samples": [...]}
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

        public init(now: @escaping @Sendable () -> UInt64, mainCPUNanos: @escaping @Sendable () -> UInt64?,
                    takeGapMaxNanos: @escaping @Sendable () -> UInt64,
                    gapCounts: @escaping @Sendable () -> (over60Hz: UInt64, over120Hz: UInt64),
                    mainWakes: @escaping @Sendable () -> UInt64, stalls: @escaping @Sendable () -> (count: UInt64, totalNanos: UInt64),
                    passes: @escaping @Sendable () -> [SignpostName: SignpostTally.Entry]) {
            self.now = now
            self.mainCPUNanos = mainCPUNanos
            self.takeGapMaxNanos = takeGapMaxNanos
            self.gapCounts = gapCounts
            self.mainWakes = mainWakes
            self.stalls = stalls
            self.passes = passes
        }

        /// `watchdog`'s main-thread counters, `counters`' gaps (``noteGap(_:)``) and `tally`'s passes. Holds the
        /// watchdog and the counters weakly (the watchdog owns the counters).
        init(watchdog: MainThreadWatchdog, counters: PerfCounters, tally: SignpostTally) {
            weak let watchdog = watchdog
            weak let counters = counters
            self.init(
                now: { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
                mainCPUNanos: { watchdog?.busy.mainThreadCPUNanos() },
                takeGapMaxNanos: { counters?.windowGapMaxNanos.exchange(0, ordering: .relaxed) ?? 0 },
                gapCounts: { counters.map { ($0.gapsOver60Hz.load(ordering: .relaxed), $0.gapsOver120Hz.load(ordering: .relaxed)) } ?? (0, 0) },
                mainWakes: { watchdog?.mainRunLoopWakes ?? 0 },
                stalls: {
                    guard let summary = watchdog?.log.summary else { return (0, 0) }
                    return (UInt64(clamping: summary.count), PerfCounters.nanos(summary.totalDuration))
                },
                passes: { tally.drainMax() })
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
        var processByPID: [Int32: Process]
        var named: [String: PerfSlots.Reading] = [:]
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
        /// ``PerfSlots``' named slots, by id: a count or a sum is this window's delta, a max the window's largest.
        public var named: [String: PerfSlots.Value] = [:]
    }

    struct State: Sendable {
        var last: Reading?
        /// Oldest first; at most ``capacity``.
        var samples: [Sample] = []
        var sequence: UInt64 = 0
    }

    public static let method = "perf.counters"
    /// The longest window: 10 s.
    public static let defaultWindow: Duration = .seconds(10)
    /// An hour of awake windows.
    public static let capacity = 360

    private let sources: Mutex<Sources?>
    /// The process source, in a struct so the lock never re-wraps the closure (#40144).
    private struct ProcessSource: Sendable { var read: @Sendable () -> [Process] }
    private let processes = Mutex(ProcessSource(read: { [] }))
    private let window: Duration
    /// The named slots each window drains; code that bumps one is handed this (inject it, no global).
    public let slots: PerfSlots
    private let capacity: Int
    private let state = Mutex(State())
    /// Every read: off the main thread, at utility.
    private let queue = DispatchQueue(label: "com.cmuxterm.next.perf-counters", qos: .utility)
    private let timer: DemandTimer
    /// A window is open (its deadline pending, or its read queued).
    private let measuring = Atomic<Bool>(false)
    /// The main run loop woke while a window was open: the next opens at its end.
    private let awakeDuringWindow = Atomic<Bool>(false)
    /// The longest main-thread work gap since the last window's read (``noteGap(_:)``; no bench resets it).
    let windowGapMaxNanos = Atomic<UInt64>(0)
    /// Main-thread work gaps over 8.3 ms and over 16.7 ms since launch (frames a 120 Hz and a 60 Hz display
    /// missed); never reset, readers diff two reads.
    let gapsOver120Hz = Atomic<UInt64>(0)
    let gapsOver60Hz = Atomic<UInt64>(0)

    /// - Parameters:
    ///   - sources: Where windows read; nil until ``attach(_:)`` (the watchdog attaches itself once made).
    ///   - window: The longest window (tests pass a short one).
    ///   - slots: The named slots each window drains (``PerfSlots``).
    public init(sources: Sources? = nil, window: Duration = PerfCounters.defaultWindow, capacity: Int = PerfCounters.capacity,
                ledger: WakeupLedger = .shared, slots: PerfSlots = PerfSlots()) {
        self.sources = Mutex(sources)
        self.slots = slots
        self.window = window
        self.capacity = max(1, capacity)
        // A window may end up to half its length early on a wake that already happened (WakeCoalescer).
        timer = DemandTimer(owner: "PerfCounters.window", ledger: ledger, early: window / 2)
    }

    func attach(_ sources: Sources) { self.sources.withLock { $0 = sources } }

    /// Reads `watchdog`'s main-thread counters and the signpost mirror's pass tally (the watchdog's init).
    func attach(watchdog: MainThreadWatchdog) {
        attach(Sources(watchdog: watchdog, counters: self, tally: SignpostMetricKitMirror.shared.tally))
    }

    /// One main-thread work gap ended (the watchdog's heartbeat, `nanos` long). Relaxed atomics only.
    public func noteGap(_ nanos: UInt64) {
        var longest = windowGapMaxNanos.load(ordering: .relaxed)
        while nanos > longest {
            let swap = windowGapMaxNanos.compareExchange(expected: longest, desired: nanos, ordering: .relaxed)
            if swap.exchanged { break }
            longest = swap.original
        }
        if nanos >= 8_333_333 { gapsOver120Hz.add(1, ordering: .relaxed) }
        if nanos >= 16_666_667 { gapsOver60Hz.add(1, ordering: .relaxed) }
    }

    /// Supplies the processes each window reads (the App's: ``AppProcesses/counted()``). Any thread.
    public func setProcessSource(_ source: @escaping @Sendable () -> [Process]) {
        processes.withLock { $0 = ProcessSource(read: source) }
    }

    /// The main run loop woke: opens a window when none is open. Two atomics; never reads the kernel.
    public func noteAwake() {
        guard measuring.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else {
            awakeDuringWindow.store(true, ordering: .relaxed)
            return
        }
        awakeDuringWindow.store(false, ordering: .relaxed)
        queue.async { [self] in openWindow() }
    }

    /// On the queue: reads (closing the window before, if any) and sets the deadline.
    private func openWindow() {
        sample()
        timer.schedule(after: window, reason: "window") { [weak self] in self?.queue.async { self?.closeWindow() } }
    }

    /// On the queue: the deadline fired. The next window opens only if the app woke during this one.
    private func closeWindow() {
        if awakeDuringWindow.exchange(false, ordering: .relaxed) {
            openWindow()
        } else {
            sample()
            measuring.store(false, ordering: .releasing)
        }
    }

    /// Reads every source and appends the window since the previous read (the first read appends nothing).
    func sample() {
        guard let reading = read() else { return }
        state.withLock { state in
            defer { state.last = reading }
            guard let last = state.last else { return }
            state.sequence += 1
            state.samples.append(Self.delta(from: last, to: reading, sequence: state.sequence))
            if state.samples.count > capacity { state.samples.removeFirst(state.samples.count - capacity) }
        }
    }

    private func read() -> Reading? {
        guard let sources = sources.withLock({ $0 }) else { return nil }
        let processes = processes.withLock { $0 }.read()
        return Reading(at: sources.now(), gapMax: sources.takeGapMaxNanos(), mainCPUNanos: sources.mainCPUNanos(),
                       gaps: sources.gapCounts(), mainWakes: sources.mainWakes(), stalls: sources.stalls(), passes: sources.passes(),
                       processByPID: Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first }),
                       named: slots.read())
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
        let processes = now.processByPID.values.sorted { $0.pid < $1.pid }.map { process -> Sample.ProcessDelta in
            let before = last.processByPID[process.pid]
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
                      stallNanos: minus(now.stalls.totalNanos, last.stalls.totalNanos), passes: passes, processes: processes,
                      named: PerfSlots.delta(from: last.named, to: now.named))
    }

    private static func minus(_ a: UInt64, _ b: UInt64) -> UInt64 { a >= b ? a - b : a }

    /// `duration` in whole nanoseconds, 0 when negative, saturating (no floating-point conversion).
    static func nanos(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let whole = UInt64(clamping: seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if whole.overflow { return .max }
        let sum = whole.partialValue.addingReportingOverflow(UInt64(clamping: attoseconds / 1_000_000_000))
        return sum.overflow ? .max : sum.partialValue
    }

    /// The windows after `sequence`, oldest first.
    public func samples(after sequence: UInt64 = 0) -> [Sample] {
        state.withLock { state in state.samples.filter { $0.sequence > sequence } }
    }

    /// `perf.counters`: `{"since": N}` gives the windows after sequence N (default: all kept). Answers
    /// `{"window_s", "capacity", "samples": [...]}`, oldest first. Any thread; no `perf.probes.enable` needed.
    public func json(_ params: [String: JSONValue]) throws -> JSONValue {
        var since: UInt64 = 0
        if let value = params["since"] {
            guard let number = value.doubleValue, number >= 0, let whole = UInt64(exactly: number) else {
                throw ControlError.invalidParams("since must be a whole number at least 0")
            }
            since = whole
        }
        return [
            "window_s": .number(window.fractionalMilliseconds / 1_000),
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
            "named": .object(named.mapValues(\.json)),
            "processes": .array(processes.map { process in
                [
                    "pid": JSONValue(Int(truncatingIfNeeded: process.pid)), "kind": .string(process.kind), "name": .string(process.name),
                    "cpu_ms": Self.ms(process.cpuNanos), "wakeups": JSONValue(Int(clamping: process.wakeups)),
                    "footprint_mb": .number((Double(process.footprintBytes) / 1_048_576 * 10).rounded() / 10),
                ]
            }),
        ]
    }
}
