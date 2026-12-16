#if os(iOS)
import Darwin
import Foundation
import os

/// Reads the process: footprint, headroom before the memory limit, CPU time, thermal state, Low
/// Power Mode, free disk space. Each reading is one system call or a property read, except free
/// disk space: that is file-system work, read away from the main thread, and a sample carries the
/// last reading that ended.
///
/// Required-reason APIs: the monotonic clock is the one the manifest already declares for timing
/// within the app (`SystemBootTime` 35F9.1). Free disk space is read only when `includesDiskSpace`
/// is set: its declared reason (`DiskSpace` E174.1, checking space before a write) does not cover
/// telemetry, so App Store builds leave it out (docs/OBSERVABILITY.md, "Resources").
@MainActor
public final class SystemResourceProbe {
    private nonisolated static let mebibyte = 1_048_576.0
    /// Free space is read at most this often: it is the dearest reading, and it changes slowly.
    private static let diskInterval: Double = 300

    private let origin = ContinuousClock.now
    private let memoryWarnings: @MainActor () -> Int
    private let includesDiskSpace: Bool
    private let readDiskFreeMB: @Sendable () -> Double?
    private var lastDiskRead: Double?
    private var diskFreeMB: Double?
    /// The free-space reading under way or last made; `diskFreeMB` has its value once it ends.
    private(set) var diskRead: Task<Void, Never>?

    public convenience init(memoryWarnings: @escaping @MainActor () -> Int, includesDiskSpace: Bool) {
        self.init(memoryWarnings: memoryWarnings, includesDiskSpace: includesDiskSpace,
                  readDiskFreeMB: { SystemResourceProbe.systemDiskFreeMB() })
    }

    /// - Parameter readDiskFreeMB: the free-space reading, in MiB (the system's; a test passes its own to see where it runs).
    init(memoryWarnings: @escaping @MainActor () -> Int, includesDiskSpace: Bool,
         readDiskFreeMB: @escaping @Sendable () -> Double?) {
        self.memoryWarnings = memoryWarnings
        self.includesDiskSpace = includesDiskSpace
        self.readDiskFreeMB = readDiskFreeMB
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
        // Read away from the main thread: it held it 37 to 57 ms each time on an iPhone 16 Plus
        // (2026-12-11). This sample carries the reading before it (none the first time), the next
        // one this.
        diskRead = Task.detached(priority: .utility) { [weak self, readDiskFreeMB] in
            let read = readDiskFreeMB()
            await MainActor.run {
                // A reading that ends after a later one began is dropped: the later one is the value.
                guard let self, self.lastDiskRead == uptime else { return }
                self.diskFreeMB = read
            }
        }
        return diskFreeMB
    }

    /// The home volume's capacity for important usage, in MiB. File-system work: the system asks its
    /// cache-delete service how much it could free.
    nonisolated static func systemDiskFreeMB() -> Double? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let bytes = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        return bytes.map { Double($0) / mebibyte }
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
