import CmuxNextSettings

/// A finished main-thread stall, between `MainThreadWatchdog.endStall(start:nanos:cpuNanos:beat:)` and `finishStall(_:)`.
struct EndedStall {
    var start: UInt64
    var nanos: UInt64
    var cpuNanos: UInt64
    var addresses: [UInt]
    var details: [String: JSONValue]
    /// The highest host load read while the stall ran (`MainThreadWatchdog.stallHost(beat:)`).
    var host: HostLoad?
    /// This process's CPU in cores since the watchdog sampled the stall (`MainThreadWatchdog.stallProcessCores(beat:)`).
    var processCores: Double?
}
