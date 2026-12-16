import CmuxNextCompat
public import Darwin

/// The helpers an app started that are still running, by pid, for its control socket: in `cmuxOnly` mode it refuses
/// them and all they start (PROTOCOL.md, "Isolation and safety"). That mode admits what cmux started, and a helper
/// is cmux's child, but it is another program.
public nonisolated final class RemoteLayerHelperPIDs: Sendable {
    private let pids = Mutex<Set<pid_t>>([])

    public init() {}

    /// The helpers running now. A pid leaves when its exit is reaped, not before: until then no other process can
    /// have it, and after, the system may hand it out again, to a process that must not be refused for it.
    public var current: Set<pid_t> { pids.withLock { $0 } }

    func insert(_ pid: pid_t) {
        _ = pids.withLock { $0.insert(pid) }
    }

    func remove(_ pid: pid_t) {
        _ = pids.withLock { $0.remove(pid) }
    }
}

/// One started helper's end: its exit watcher marks it, so a late kill never signals a pid the system reused.
nonisolated final class RemoteLayerHelperEnding: Sendable {
    let pid: pid_t
    private let ended = Mutex(false)

    init(pid: pid_t) {
        self.pid = pid
    }

    func markEnded() {
        ended.withLock { $0 = true }
    }

    /// SIGKILL, unless the helper already exited. The watcher marks the end right after it reaps the pid, so the
    /// only gap is those few instructions; macOS hands out pids in increasing order, so the pid is not reused in it.
    func killUnlessEnded() {
        ended.withLock { ended in
            if !ended, pid > 0 { Darwin.kill(pid, SIGKILL) }
        }
    }
}
