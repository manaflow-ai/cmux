public import CmuxNextCompat
public import CmuxNextWakeups
public import Darwin
public import Foundation
public import Sentry

/// A process that contributed to the app's physical footprint sample.
public nonisolated struct MemoryPressureOwner: Sendable, Equatable {
    public let name: String
    public let footprintMegabytes: Int

    public init(name: String, footprintMegabytes: Int) {
        self.name = name
        self.footprintMegabytes = footprintMegabytes
    }

    var eventValue: String { "\(name):\(footprintMegabytes)" }
}

/// How a cmux process ended out of memory: killed by jetsam (the kernel's out-of-memory killer), or ended with
/// no signal, exception or quit while the kernel reported memory pressure (SIGKILL from Force Quit in the
/// "Your system has run out of application memory" window leaves no other record).
public nonisolated struct MemoryExit: Sendable, Equatable {
    /// The process (`cmux`, `cmux Helper (Renderer)`): an executable name, never a path.
    public var process: String
    /// Jetsam's reason (`low-swap`, `per-process-limit`, `vm-pageshortage`); nil without a jetsam record.
    public var jetsamReason: String?
    /// Its lifetime peak physical footprint, in megabytes; nil when unknown.
    public var peakFootprintMegabytes: Int?
    /// How long it ran, in seconds: awake time from a jetsam record, else launch to the last run marker write.
    public var uptimeSeconds: Int?
    /// The last memory pressure level the app saw (`warning`, `critical`); nil at normal or unknown.
    public var memoryPressure: String?
    /// The other cmux processes the same jetsam record killed or named largest (`name:MB`).
    public var others: [String]

    public init(process: String, jetsamReason: String? = nil, peakFootprintMegabytes: Int? = nil, uptimeSeconds: Int? = nil,
                memoryPressure: String? = nil, others: [String] = []) {
        self.process = process
        self.jetsamReason = jetsamReason
        self.peakFootprintMegabytes = peakFootprintMegabytes
        self.uptimeSeconds = uptimeSeconds
        self.memoryPressure = memoryPressure
        self.others = Array(others.prefix(8))
    }
}

/// The bounded, privacy-safe payload sent for a memory incident.
public nonisolated struct MemoryPressureReport: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case warning
        case critical
        case highFootprint = "high_footprint"
        /// The app's previous run ended with no signal, exception or quit, under memory pressure or after a high
        /// footprint, and no jetsam record names it.
        case previousOOM = "previous_oom"
        /// Jetsam killed a cmux process (the app's previous run, the daemon, a host, a Chromium helper).
        case jetsamKill = "jetsam_kill"
        /// The system ran out of memory and a cmux process held the most of it; jetsam killed others.
        case jetsamLargest = "jetsam_largest"
    }

    public let kind: Kind
    public let footprintMegabytes: Int
    public let topOwners: [MemoryPressureOwner]
    public let uptimeNanos: UInt64
    /// The ended (or largest) process, for ``Kind/previousOOM``, ``Kind/jetsamKill`` and ``Kind/jetsamLargest``.
    public let exit: MemoryExit?

    public init(kind: Kind, footprintMegabytes: Int, topOwners: [MemoryPressureOwner], uptimeNanos: UInt64,
                exit: MemoryExit? = nil) {
        self.kind = kind
        self.footprintMegabytes = max(0, footprintMegabytes)
        self.topOwners = Array(topOwners.prefix(8))
        self.uptimeNanos = uptimeNanos
        self.exit = exit
    }

    /// The report for `exit`, its footprint at the end (or at the last record), its uptime as ``uptimeNanos``.
    public init(kind: Kind, footprintMegabytes: Int, exit: MemoryExit) {
        let nanos = UInt64(max(0, exit.uptimeSeconds ?? 0)).multipliedReportingOverflow(by: 1_000_000_000)
        self.init(kind: kind, footprintMegabytes: footprintMegabytes, topOwners: [],
                  uptimeNanos: nanos.overflow ? .max : nanos.partialValue, exit: exit)
    }

    /// The event at the Sentry capture boundary. The reporter's normal
    /// `beforeSend` hook adds the app, release and install labels.
    public func event() -> Event {
        let event = Event(level: .error)
        let message = "cmux memory \(kind.rawValue)"
        event.message = SentryMessage(formatted: message)
        let exception = Exception(value: message, type: "MemoryPressure")
        let mechanism = Mechanism(type: "cmux_memory_pressure")
        mechanism.handled = true
        exception.mechanism = mechanism
        event.exceptions = [exception]
        event.fingerprint = ["memory-pressure", kind.rawValue] + (exit.map { [$0.process] } ?? [])
        var tags = ["memory_event": kind.rawValue]
        var extra: [String: Any] = [
            "footprint_mb": footprintMegabytes,
            "top_owners": topOwners.map(\.eventValue),
            "uptime_nanos": uptimeNanos,
        ]
        if let exit {
            tags["process"] = exit.process
            if let reason = exit.jetsamReason { tags["jetsam_reason"] = reason }
            if let pressure = exit.memoryPressure { tags["memory_pressure"] = pressure }
            if let peak = exit.peakFootprintMegabytes { extra["peak_footprint_mb"] = peak }
            if let uptime = exit.uptimeSeconds { extra["uptime_seconds"] = uptime }
            if !exit.others.isEmpty { extra["other_processes"] = exit.others }
        }
        event.tags = tags
        event.extra = extra
        return event
    }
}

/// A process-tree footprint sample. It contains no paths or command lines.
public nonisolated struct MemoryPressureSnapshot: Sendable, Equatable {
    public let footprintMegabytes: Int
    public let topOwners: [MemoryPressureOwner]
    public let uptimeNanos: UInt64

    public init(footprintMegabytes: Int, topOwners: [MemoryPressureOwner], uptimeNanos: UInt64) {
        self.footprintMegabytes = max(0, footprintMegabytes)
        self.topOwners = Array(topOwners.prefix(8))
        self.uptimeNanos = uptimeNanos
    }

    /// Samples this app and its descendants off the main thread.
    public static func current(maxOwners: Int = 5) -> Self {
        let root = getpid()
        var pending = [root]
        var pids: Set<pid_t> = [root]
        while let pid = pending.popLast() {
            for child in ProcessUsage.children(of: pid) where pids.insert(child).inserted {
                pending.append(child)
            }
        }

        let samples = pids.compactMap(ProcessUsage.sample)
        let app = samples.first { $0.pid == root }
        let owners = samples.sorted { lhs, rhs in
            if lhs.physFootprint != rhs.physFootprint { return lhs.physFootprint > rhs.physFootprint }
            return lhs.pid < rhs.pid
        }.prefix(max(0, maxOwners)).map {
            MemoryPressureOwner(name: $0.name.isEmpty ? "unknown" : $0.name,
                                 footprintMegabytes: Int($0.physFootprint / 1_048_576))
        }
        let footprint = app.map { Int($0.physFootprint / 1_048_576) } ?? 0
        let uptime = app?.uptimeNanos ?? clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return Self(footprintMegabytes: footprint, topOwners: Array(owners), uptimeNanos: uptime)
    }
}

/// Token-bucket limiter for memory reports. Memory pressure can deliver a
/// burst of changes while the system is reclaiming pages, so the capture path
/// must stay bounded even when the signal keeps oscillating.
public nonisolated struct MemoryPressureRateLimiter: Sendable, Equatable {
    public let capacity: Int
    public let refillNanos: UInt64
    private var tokens: Int
    private var lastRefillNanos: UInt64?

    public init(capacity: Int = 4, refillNanos: UInt64 = 900_000_000_000) {
        self.capacity = max(1, capacity)
        self.refillNanos = max(1, refillNanos)
        tokens = max(1, capacity)
    }

    public mutating func admit(nowNanos: UInt64) -> Bool {
        if let lastRefillNanos {
            if nowNanos > lastRefillNanos {
                let earned = (nowNanos - lastRefillNanos) / refillNanos
                if earned > 0 {
                    tokens = min(capacity, tokens + Int(clamping: earned))
                    self.lastRefillNanos = lastRefillNanos &+ earned &* refillNanos
                }
            }
        } else {
            lastRefillNanos = nowNanos
        }
        guard tokens > 0 else { return false }
        tokens -= 1
        return true
    }
}

/// Converts pressure and footprint samples into rate-limited Sentry reports.
public final class MemoryPressureReporter: Sendable {
    public typealias Sink = @Sendable (MemoryPressureReport) -> Void

    public static let defaultHighFootprintMegabytes = 4 * 1024
    public static let highFootprintEnvironmentKey = "CMUX_NEXT_MEMORY_FOOTPRINT_MB"

    private let isEnabled: @Sendable () -> Bool
    private let sink: Sink
    private let limiter: Mutex<MemoryPressureRateLimiter>
    /// The footprint that counts as high (`CMUX_NEXT_MEMORY_FOOTPRINT_MB`, else 4 GB).
    let highFootprintMegabytes: Int
    private let uptime: @Sendable () -> UInt64
    #if DEBUG || CMUX_BENCH_HOOKS
    // Lock carve-out: counted on the main actor (each level handed out), read by the debug socket. O(1) sections.
    private let handed = Mutex(0)

    /// How many levels ``follow(_:sample:)`` was handed, each with its one footprint sample (`debug.hibernation.pressure`).
    public var levelsSampled: Int { handed.withLock { $0 } }
    #endif

    public convenience init(reporter: CrashReporter,
                             limiter: MemoryPressureRateLimiter = MemoryPressureRateLimiter(),
                             highFootprintMegabytes: Int = MemoryPressureReporter.highFootprintThreshold()) {
        self.init(limiter: limiter, isEnabled: { reporter.isStarted }, highFootprintMegabytes: highFootprintMegabytes,
                  sink: { reporter.reportMemoryPressure($0) })
    }

    public init(limiter: MemoryPressureRateLimiter = MemoryPressureRateLimiter(),
                isEnabled: @escaping @Sendable () -> Bool,
                highFootprintMegabytes: Int = MemoryPressureReporter.defaultHighFootprintMegabytes,
                sink: @escaping Sink,
                uptime: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }) {
        self.limiter = Mutex(limiter)
        self.isEnabled = isEnabled
        self.highFootprintMegabytes = max(1, highFootprintMegabytes)
        self.sink = sink
        self.uptime = uptime
    }

    /// Notes each level `events` hand it, with a footprint sample taken off the main thread (`sample`, the process tree
    /// by default). The events hand a subscriber a level only when it changed, so a reading that repeats the level (each
    /// re-read under lasting pressure: a New Tab's warm, a hibernation pass) starts no sample and sends no report.
    ///
    /// - Parameters:
    ///   - events: The app's memory pressure events.
    ///   - sample: Samples the footprint (off the main thread); a test passes its own.
    ///   - onLevel: Main-actor work for each level too (the app rewrites the run marker's context, which keeps it).
    /// - Returns: The registration; keep it in a stored property.
    public func follow(_ events: MemoryPressureEvents,
                       sample: @escaping @Sendable () -> MemoryPressureSnapshot = { MemoryPressureSnapshot.current() },
                       onLevel: @escaping @MainActor @Sendable (MemoryPressureLevel) -> Void = { _ in })
        -> MainActorHandlerRegistration<MemoryPressureLevel> {
        #if DEBUG || CMUX_BENCH_HOOKS
        // A level injected through the debug override (`debug.hibernation.pressure`) is no kernel reading: it is
        // counted and sampled like one, and never sent as a report.
        let injection = events.debugOverride
        return events.observe { [weak self, weak injection] level in
            let reports = injection?.injected == nil
            // An injected level is no kernel reading: the run marker never keeps it.
            if reports { onLevel(level) }
            guard let self else { return }
            handed.withLock { $0 += 1 }
            Task.detached(priority: .utility) {
                let snapshot = sample()
                if reports { self.note(level: level, snapshot: snapshot) }
            }
        }
        #else
        events.observe { [weak self] level in
            onLevel(level)
            guard let self else { return }
            Task.detached(priority: .utility) { self.note(level: level, snapshot: sample()) }
        }
        #endif
    }

    /// Reports a kernel pressure transition with its contemporaneous sample.
    @discardableResult
    public func note(level: MemoryPressureLevel, snapshot: MemoryPressureSnapshot) -> Bool {
        let kind: MemoryPressureReport.Kind = switch level {
        case .normal: .highFootprint
        case .warning: .warning
        case .critical: .critical
        }
        if level == .normal, snapshot.footprintMegabytes < highFootprintMegabytes { return false }
        return send(MemoryPressureReport(kind: kind, footprintMegabytes: snapshot.footprintMegabytes,
                                         topOwners: snapshot.topOwners, uptimeNanos: snapshot.uptimeNanos))
    }

    /// Reports how the app's previous run ended out of memory, found at launch (``MemoryExit``).
    @discardableResult
    public func notePreviousExit(_ report: MemoryPressureReport) -> Bool {
        send(report)
    }

    /// Crash reports are on this launch: false with the crash-report opt-out, so nothing is read or sent.
    public var isReporting: Bool { isEnabled() }

    private func send(_ report: MemoryPressureReport) -> Bool {
        guard isEnabled() else { return false }
        let now = uptime()
        guard limiter.withLock({ $0.admit(nowNanos: now) }) else { return false }
        sink(report)
        return true
    }

    public static func highFootprintThreshold(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        max(256, environment[highFootprintEnvironmentKey].flatMap(Int.init) ?? defaultHighFootprintMegabytes)
    }
}

public extension CrashReporter {
    /// Captures one bounded memory-pressure event at Sentry's event boundary.
    nonisolated func reportMemoryPressure(_ report: MemoryPressureReport) {
        guard isStarted else { return }
        SentrySDK.capture(event: report.event())
    }
}
