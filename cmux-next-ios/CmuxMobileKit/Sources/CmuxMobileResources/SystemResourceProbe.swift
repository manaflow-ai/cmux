#if os(iOS)
import Darwin
import Foundation
import os

/// Reads the process: footprint, headroom before the memory limit, CPU time, thermal state, Low
/// Power Mode, free disk space. Each reading is one system call or a property read.
///
/// Required-reason APIs: the monotonic clock is the one the manifest already declares for timing
/// within the app (`SystemBootTime` 35F9.1). Free disk space is read only when `includesDiskSpace`
/// is set: its declared reason (`DiskSpace` E174.1, checking space before a write) does not cover
/// telemetry, so App Store builds leave it out (docs/OBSERVABILITY.md, "Resources").
@MainActor
public final class SystemResourceProbe {
    private static let mebibyte = 1_048_576.0
    /// Free space is read at most this often: it is the dearest reading, and it changes slowly.
    private static let diskInterval: Double = 300

    private let origin = ContinuousClock.now
    private let memoryWarnings: @MainActor () -> Int
    private let includesDiskSpace: Bool
    private var lastDiskRead: Double?
    private var diskFreeMB: Double?

    public init(memoryWarnings: @escaping @MainActor () -> Int, includesDiskSpace: Bool) {
        self.memoryWarnings = memoryWarnings
        self.includesDiskSpace = includesDiskSpace
    }

    public func sample() -> ResourceSample {
        let uptime = Self.seconds(ContinuousClock.now - origin)
        let info = ProcessInfo.processInfo
        return ResourceSample(
            uptimeS: uptime,
            footprintMB: Self.footprintBytes() / Self.mebibyte,
            availMB: Self.availableBytes().map { $0 / Self.mebibyte },
            thermal: ThermalLevel(info.thermalState),
            lowPower: info.isLowPowerModeEnabled,
            diskFreeMB: includesDiskSpace ? diskFree(at: uptime) : nil,
            memoryWarnings: memoryWarnings(),
            cpuTimeS: Self.cpuSeconds()
        )
    }

    private func diskFree(at uptime: Double) -> Double? {
        if let lastDiskRead, uptime - lastDiskRead < Self.diskInterval { return diskFreeMB }
        lastDiskRead = uptime
        if Self.readsDiskAway {
            // Read away from the main thread; this sample carries the reading before it (none the
            // first time), the next one this.
            Task.detached(priority: .utility) { [weak self] in
                let read = Self.readDiskFreeMB()
                await MainActor.run { self?.diskFreeMB = read }
            }
            return diskFreeMB
        }
        diskFreeMB = Self.readDiskFreeMB()
        return diskFreeMB
    }

    /// `devswitch.resources.diskRead` at `away` (read once a launch; a DEBUG launch forces it with
    /// `CMUX_MOBILE_REST_FIX=disk` or `all`): the free-space reading is taken away from the main
    /// thread. It is file-system work (the volume's capacity for important usage asks the system's
    /// cache-delete service), and it ran on the main thread each time the app came to the front and
    /// every five minutes after: two holds of 40 and 49 ms on an iPhone 16 Plus (2026-12-11).
    static let readsDiskAway: Bool = {
        #if DEBUG
        let forced = (ProcessInfo.processInfo.environment["CMUX_MOBILE_REST_FIX"] ?? "").split(separator: ",")
        if forced.contains("disk") || forced.contains("all") { return true }
        #endif
        return UserDefaults.standard.string(forKey: "devswitch.resources.diskRead") == "away"
    }()

    private nonisolated static func readDiskFreeMB() -> Double? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let bytes = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        return bytes.map { Double($0) / 1_048_576.0 }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    /// `phys_footprint` from `TASK_VM_INFO`: what the system's memory limit counts.
    private static func footprintBytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) : 0
    }

    /// Bytes the process can still allocate before the system ends it; nil when the system gives none (0).
    private static func availableBytes() -> Double? {
        let bytes = os_proc_available_memory()
        return bytes > 0 ? Double(bytes) : nil
    }

    /// User plus system CPU time of every thread, in seconds.
    private static func cpuSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
#endif
