import Foundation

/// The phone's thermal state, in the order of the catalog's `thermal_worst`.
public enum ThermalLevel: Int, Sendable, Comparable, CaseIterable {
    case nominal
    case fair
    case serious
    case critical

    public static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    var code: String {
        switch self {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        }
    }

    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .critical
        }
    }
}

/// One reading of the process, taken on a foreground tick.
public struct ResourceSample: Sendable, Equatable {
    /// A monotonic clock in seconds (any origin): the difference between two samples is the time between them.
    public var uptimeS: Double
    /// `phys_footprint`, the number the system's memory limit and jetsam compare, in MiB.
    public var footprintMB: Double
    /// `os_proc_available_memory()` in MiB; nil where the system gives none.
    public var availMB: Double?
    public var thermal: ThermalLevel
    public var lowPower: Bool
    /// Free disk space for important usage, in MiB; nil when not read (App Store builds, see OBSERVABILITY.md)
    /// and until the first reading ends.
    public var diskFreeMB: Double?
    /// `MemoryPressure.warnings`: memory warnings handled since launch.
    public var memoryWarnings: Int
    /// The process's CPU time (user + system) in seconds since launch.
    public var cpuTimeS: Double?

    public init(
        uptimeS: Double,
        footprintMB: Double,
        availMB: Double? = nil,
        thermal: ThermalLevel = .nominal,
        lowPower: Bool = false,
        diskFreeMB: Double? = nil,
        memoryWarnings: Int = 0,
        cpuTimeS: Double? = nil
    ) {
        self.uptimeS = uptimeS
        self.footprintMB = footprintMB
        self.availMB = availMB
        self.thermal = thermal
        self.lowPower = lowPower
        self.diskFreeMB = diskFreeMB
        self.memoryWarnings = memoryWarnings
        self.cpuTimeS = cpuTimeS
    }
}
