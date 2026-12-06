public import Foundation

/// The host's memory pressure as the budget reads it (macOS
/// kern.memorystatus_vm_pressure_level 1, 2, 4; the dispatch source's events).
/// acpmux reports `unknown` when it cannot read the level; it counts as normal.
public enum HostMemoryPressure: String, Comparable, Sendable, Codable {
    case normal, warn, critical, unknown

    public init(sysctlLevel: Int32) {
        self = sysctlLevel >= 4 ? .critical : sysctlLevel >= 2 ? .warn : .normal
    }

    private var rank: Int { self == .critical ? 2 : self == .warn ? 1 : 0 }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

    /// Over a budget whose formula allows up to `allowed` ("normal" or "warn"):
    /// critical always is.
    public func isOver(allowing allowed: String) -> Bool {
        rank > (allowed == "warn" ? 1 : 0)
    }
}

/// The contract's verdict, as acpmux reports it in `host_pressure` (in
/// `_acpmux/status` and `acpmux daemon status --json`, cmux-tui
/// `host_pressure.rs`): what the host is at against its budget and why it is
/// over, one phrase per reason, in acpmux's words.
public struct HostBudgetVerdict: Codable, Equatable, Sendable {
    public var host: String
    public var cores: Int
    /// "performance", "physical" or "logical": which cores `cores` counts.
    public var coresKind: String?
    /// nil when the host could not read it.
    public var load1: Double?
    public var loadLimit: Double
    public var pressure: HostMemoryPressure
    /// nil until two samples.
    public var swapMBPerMin: Double?
    /// nil when the host could not read it.
    public var availableRAMFraction: Double?
    public var over: [String]
    public var ok: Bool
    /// The formula's allowance this verdict was judged with (only the key
    /// `with(pressure:)` needs).
    public var formula: Allowance?
    /// What acpmux knows and the app does not (absent in a local verdict).
    public var localTurns: Int?
    public var backgroundProcesses: Int?
    public var top: [HostBudgetSession]?
    /// One gauge per pressure the verdict carries (cmux-host-budget `gauges.rs`, RFD 0182 B10), in
    /// its order; absent from an older daemon's verdict.
    public var gauges: [HostPressureGauge]?
    /// acpmux's answer to whether launchd holds so many Mach ports that the level is critical on its
    /// own (cmux-host-budget `launchd_ports::is_critical`; macOS panics at the cap). Rust owns the
    /// line: the app reads this, never a copy of the number. Absent from a local or older verdict.
    public var launchdPortsCritical: Bool?

    enum CodingKeys: String, CodingKey {
        case host, cores, load1, pressure, over, ok, top, formula, gauges
        case loadLimit = "load_limit"
        case coresKind = "cores_kind"
        case availableRAMFraction = "available_ram_fraction"
        case swapMBPerMin = "swap_mb_per_min"
        case localTurns = "local_turns"
        case backgroundProcesses = "background_processes"
        case launchdPortsCritical = "launchd_ports_critical"
    }

    /// `formula.pressure` of a verdict: the highest memory pressure within budget.
    public struct Allowance: Codable, Equatable, Sendable {
        public var pressure: String?
    }

    /// A verdict from this Mac's own numbers with acpmux's reasons and tests
    /// (cmux-tui host_pressure.rs `evaluate`): load at or over its limit, memory
    /// pressure over the formula's allowance, available RAM under its fraction,
    /// swap growing faster than its limit.
    public init(host: String, cores: Int, coresKind: String = "performance", load1: Double, pressure: HostMemoryPressure,
                availableRAMFraction: Double?, swapMBPerMin: Double?, formula: HostBudgetFormula = HostBudgetFormula()) {
        self.host = host
        self.cores = cores
        self.coresKind = coresKind
        self.load1 = load1
        loadLimit = formula.loadLimit(cores: cores)
        self.pressure = pressure
        self.availableRAMFraction = availableRAMFraction
        self.swapMBPerMin = swapMBPerMin
        self.formula = Allowance(pressure: formula.pressure)
        var over: [String] = []
        if load1 >= loadLimit {
            let kind = coresKind == "performance" ? "P-cores" : "cores"
            over.append(String(format: "load1 %.1f >= %g", load1, loadLimit) + " (\(cores) \(kind))")
        }
        if pressure.isOver(allowing: formula.pressure) { over.append(Self.memoryReason(pressure)) }
        if let availableRAMFraction, availableRAMFraction < formula.minAvailableRAMFraction {
            over.append(String(format: "available RAM %.0f%% < %.0f%%", availableRAMFraction * 100, formula.minAvailableRAMFraction * 100))
        }
        if let swapMBPerMin, swapMBPerMin > formula.swapGrowthMBPerMin { over.append(String(format: "swap +%.0f MB/min", swapMBPerMin)) }
        self.over = over
        ok = over.isEmpty
    }

    private static let memoryPrefix = "memory pressure "
    private static func memoryReason(_ pressure: HostMemoryPressure) -> String { memoryPrefix + pressure.rawValue }

    /// The same verdict with the newer memory pressure the dispatch source
    /// reported (the contract lets the app read it itself, for speed).
    public func with(pressure newer: HostMemoryPressure) -> Self {
        guard newer != pressure else { return self }
        var copy = self
        copy.pressure = newer
        copy.over.removeAll { $0.hasPrefix(Self.memoryPrefix) }
        if newer.isOver(allowing: formula?.pressure ?? "normal") { copy.over.append(Self.memoryReason(newer)) }
        copy.ok = copy.over.isEmpty
        return copy
    }
}

/// One of acpmux's sessions in `host_pressure.top` (most background processes first).
public struct HostBudgetSession: Codable, Equatable, Sendable {
    public var sessionId: String
    public var name: String
    public var turns: Int
    public var processes: Int

    enum CodingKeys: String, CodingKey {
        case name, turns, processes
        case sessionId = "session_id"
    }
}

/// One pressure as a gauge draws it (cmux-host-budget `gauges.rs` `Gauge`): which pressure, a
/// percent (0 idle, 100 at the limit; a load past its limit passes 100), a level and the numbers
/// behind it in acpmux's words. Rust computes all of it; the app only draws it.
public struct HostPressureGauge: Codable, Equatable, Sendable {
    /// `cpu`, `memory`, `tokens`, `cache` or `mac_slots` (an unknown kind is drawn by its raw name).
    public var kind: String
    public var percent: Double
    /// `normal`, `warn` or `critical`.
    public var level: String
    public var detail: String

    public init(kind: String, percent: Double, level: String, detail: String) {
        self.kind = kind
        self.percent = percent
        self.level = level
        self.detail = detail
    }
}

extension HostBudgetVerdict {
    private struct DaemonStatus: Decodable {
        var hostPressure: HostBudgetVerdict?
        enum CodingKeys: String, CodingKey { case hostPressure = "host_pressure" }
    }

    /// `host_pressure` from `acpmux daemon status --json`; nil when this
    /// acpmux does not report one (older daemons) or the output is not JSON.
    public static func fromDaemonStatus(_ data: Data) -> Self? {
        (try? JSONDecoder().decode(DaemonStatus.self, from: data))?.hostPressure
    }
}
