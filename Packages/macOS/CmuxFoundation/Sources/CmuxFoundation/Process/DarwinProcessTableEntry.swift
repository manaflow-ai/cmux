public import Darwin

/// One process's row in the kernel process table: its birth timestamp, parent
/// and whether it has exited without being reaped.
public struct DarwinProcessTableEntry: Equatable, Sendable {
    public let pid: pid_t
    public let startSeconds: Int64
    public let startMicroseconds: Int64
    public let parentPID: pid_t
    public let isZombie: Bool

    /// Reads the row with `proc_pidinfo` and falls back to `sysctl` wherever
    /// libproc refuses: processes owned by another user (the root `login` at the
    /// head of every terminal), zombies, a process in the middle of spawn or
    /// exec, and every process a sandboxed caller did not start. Both sources
    /// report the same birth timestamp; `proc_pidinfo` costs about a fortieth as
    /// much per process. The fallback is load-bearing: zombie detection and
    /// other users' identities come only from `sysctl`.
    public static func read(pid: pid_t) -> DarwinProcessTableEntry? {
        guard pid > 0 else { return nil }
        return libprocEntry(pid: pid) ?? kernelEntry(pid: pid)
    }

    static func libprocEntry(pid: pid_t) -> DarwinProcessTableEntry? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.stride
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
              info.pbi_pid == UInt32(pid) else {
            return nil
        }
        return DarwinProcessTableEntry(
            pid: pid,
            startSeconds: Int64(info.pbi_start_tvsec),
            startMicroseconds: Int64(info.pbi_start_tvusec),
            parentPID: pid_t(info.pbi_ppid),
            isZombie: info.pbi_status == UInt32(SZOMB)
        )
    }

    static func kernelEntry(pid: pid_t) -> DarwinProcessTableEntry? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid else {
            return nil
        }
        let started = info.kp_proc.p_un.__p_starttime
        return DarwinProcessTableEntry(
            pid: pid,
            startSeconds: Int64(started.tv_sec),
            startMicroseconds: Int64(started.tv_usec),
            parentPID: pid_t(info.kp_eproc.e_ppid),
            isZombie: info.kp_proc.p_stat == Int8(SZOMB)
        )
    }
}
