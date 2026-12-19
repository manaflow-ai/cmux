public import Darwin

/// One read of the kernel's whole process table.
///
/// The kernel walks every process to answer a single-PID `KERN_PROC_PID` query,
/// so a caller that needs most processes should read the table once instead.
public struct DarwinProcessTable {
    /// Processes by PID, zombies included, as `KERN_PROC_PID` reports them.
    /// Empty when the table could not be read.
    public let processesByPID: [pid_t: kinfo_proc]

    /// Reads the current table.
    public init() {
        let stride = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else {
            processesByPID = [:]
            return
        }
        // Room for processes started since the size query; a short buffer fails the read.
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = table.count * stride
        guard sysctl(&mib, u_int(mib.count), &table, &size, nil, 0) == 0 else {
            processesByPID = [:]
            return
        }
        processesByPID = Dictionary(
            table.prefix(size / stride).map { ($0.kp_proc.p_pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }
}
