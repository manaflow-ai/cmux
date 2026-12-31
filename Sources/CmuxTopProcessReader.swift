import CmuxCore
import CmuxFoundation
import Darwin

/// Darwin reader for the current process's fixed host and effective user scope.
struct CmuxTopProcessReader: CmuxTopProcessReading {
    func enumerate() -> DarwinProcessListing { DarwinProcessEnumerator().capture() }
    func taskInfo(for pid: Int) -> proc_taskinfo? { CmuxTopProcessSnapshot.taskInfo(for: pid) }
    func resourceUsage(for pid: Int) -> rusage_info_v4? { CmuxTopProcessSnapshot.resourceUsage(for: pid) }
    func processName(pid: Int, fallback: String) -> String {
        CmuxTopProcessSnapshot.processName(pid: pid, fallback: fallback)
    }
    func processPath(pid: Int) -> String? { CmuxTopProcessSnapshot.processPath(pid: pid) }
    func scope(for pid: Int, key: CmuxTopProcessScopeCacheKey) -> CmuxTopProcessScope? {
        // No cross-census scope cache: exec can change argv/environment without
        // changing the PID's birth timestamp. In particular, absence cannot be
        // cached across authoritative restore scans.
        // Enrichment rejects the record if `pid` stopped being `key` by its end.
        CmuxTopProcessSnapshot.kernProcArgsBytes(for: pid)
            .flatMap(CmuxTopProcessSnapshot.cmuxScope(fromKernProcArgs:))
    }
    func matches(pid: Int, key: CmuxTopProcessScopeCacheKey) -> Bool {
        CmuxTopProcessSnapshot.processMatchesKey(pid, key)
    }
    func identityCheck() -> (_ pid: Int, _ key: CmuxTopProcessScopeCacheKey) -> Bool {
        let table = DarwinProcessTable().processesByPID
        // Only a mismatch costs a single-process read, so a process missing from
        // the table, or a failed table read, gets the same answer as before.
        return { pid, key in
            table[pid_t(pid)].map(CmuxTopProcessSnapshot.scopeCacheKey(from:)) == key
                || matches(pid: pid, key: key)
        }
    }
    func processHasExited(pid: Int) -> Bool {
        guard pid > 0, pid <= Int(Int32.max) else { return false }
        return PIDPresence.current(pid: pid_t(pid)) == .absent
    }
}
