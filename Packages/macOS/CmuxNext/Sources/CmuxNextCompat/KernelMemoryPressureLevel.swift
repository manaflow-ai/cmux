#if canImport(Darwin)
import Darwin
#endif

/// The kernel's memory pressure level right now (`kern.memorystatus_vm_pressure_level`), read once
/// when something needs it at a single moment: when a page's content process ended, was the Mac
/// short of memory?
///
/// ``MemoryPressureEvents`` follows the level as it changes; this reads it on demand, for code that
/// holds no subscription. One `sysctl` call, no allocation.
///
/// ```swift
/// let pressure = KernelMemoryPressureLevel().read()  // .normal, .warning or .critical
/// ```
public struct KernelMemoryPressureLevel: Sendable {
    /// Makes a reader of the system's level.
    public init() {}

    /// The current level; ``MemoryPressureLevel/normal`` when the kernel does not report one.
    public func read() -> MemoryPressureLevel {
        #if canImport(Darwin)
        var raw: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let kernel = sysctlbyname("kern.memorystatus_vm_pressure_level", &raw, &size, nil, 0) == 0 ? Self.level(kernel: raw) : .normal
        return Self.higher(kernel, Self.swapLevel())
        #else
        return .normal // Linux has no memorystatus level (the Linux package jobs only)
        #endif
    }

    /// The level swap use calls for: warning once swap holds ``swapWarningShare`` of the Mac's memory, critical at
    /// ``swapCriticalShare``. The kernel's own level stayed `normal` with 34.5 of 35.8 GB swapped on a 48 GB Mac
    /// (2026-12-03, 143 chat renderers, load 246; Leo: "so idk why the daemon/the gui itself being interactive is so
    /// dependent on ram/swap"), so nothing that frees memory under pressure ran. Swap is measured against the Mac's
    /// memory, not the swap total: macOS adds swap files as it fills them, so used over total stays high at any size.
    ///
    /// - Parameters:
    ///   - swapUsed: Bytes in swap (`vm.swapusage`'s used).
    ///   - memory: The Mac's memory in bytes (`hw.memsize`); zero reads as normal.
    public static func level(swapUsed: UInt64, memory: UInt64) -> MemoryPressureLevel {
        guard memory > 0 else { return .normal }
        let share = Double(swapUsed) / Double(memory)
        return share >= swapCriticalShare ? .critical : share >= swapWarningShare ? .warning : .normal
    }

    /// The share of the Mac's memory in swap at which the level is at least warning.
    public static let swapWarningShare = 0.25
    /// The share of the Mac's memory in swap at which the level is critical.
    public static let swapCriticalShare = 0.5

    /// The higher of two levels.
    public static func higher(_ a: MemoryPressureLevel, _ b: MemoryPressureLevel) -> MemoryPressureLevel {
        func rank(_ level: MemoryPressureLevel) -> Int {
            switch level {
            case .normal: 0
            case .warning: 1
            case .critical: 2
            }
        }
        return rank(a) >= rank(b) ? a : b
    }

    /// Swap use now (``level(swapUsed:memory:)``): two `sysctl` reads; normal when either fails.
    static func swapLevel() -> MemoryPressureLevel {
        #if canImport(Darwin)
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        var memory: UInt64 = 0
        var memorySize = MemoryLayout<UInt64>.size
        guard sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0,
              sysctlbyname("hw.memsize", &memory, &memorySize, nil, 0) == 0 else { return .normal }
        return level(swapUsed: swap.xsu_used, memory: memory)
        #else
        return .normal
        #endif
    }

    /// Maps the kernel's value (`kVMPressureNormal` 1, `kVMPressureWarning` 2, `kVMPressureUrgent` 3,
    /// `kVMPressureCritical` 4) to a ``MemoryPressureLevel``.
    ///
    /// - Parameter kernel: The raw `kern.memorystatus_vm_pressure_level` value.
    /// - Returns: The level; unknown values read as normal.
    public static func level(kernel: Int32) -> MemoryPressureLevel {
        switch kernel {
        case 2: .warning
        case 3, 4: .critical
        default: .normal
        }
    }
}
