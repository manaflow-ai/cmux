import CmuxNextCompat
public import CmuxNextControl
public import Darwin
import os

/// The helpers an app started that are still running, by pid, and what the person let each use of cmux, for its
/// control socket (PROTOCOL.md, "Isolation and safety"). A helper is cmux's child, but it is another program: the
/// socket admits it, and all it starts, only as that helper, at its level, and refuses one with none.
///
/// SECURITY: a level here comes only from ``RemoteLayerHelperLauncher``, which reads it from the person's list for
/// the code the kernel runs in that pid (``RemoteLayerHelperStanding``). Nothing a helper sends sets one.
public nonisolated final class RemoteLayerHelperPIDs: Sendable {
    private struct Running {
        var helper: ControlHelperPeer?
        var calls = 0
        var refused = 0
    }

    private struct State {
        var running: [pid_t: Running] = [:]
        var onChange: (@Sendable (pid_t) -> Void)?
        var handover: RemoteLayerCmuxHandover?
    }

    private let state = Mutex(State())
    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-layer-access")

    public init() {}

    /// The helpers running now. A pid leaves when its exit is reaped, not before: until then no other process can
    /// have it, and after, the system may hand it out again, to a process that must not be refused for it.
    public var current: Set<pid_t> { state.withLock { Set($0.running.keys) } }

    /// What the control socket asks about helpers (``ControlHelperAdmission``).
    public var admission: ControlHelperAdmission {
        ControlHelperAdmission(running: { [self] in current }, grant: { [self] in grant(of: $0) },
                               record: { [self] pid, method, refusal in record(pid, method: method, refusal: refusal) },
                               onChange: { [self] handler in state.withLock { $0.onChange = handler } })
    }

    /// How a helper with access is told where cmux is (the App sets it once the socket is up).
    public var handover: RemoteLayerCmuxHandover? {
        get { state.withLock { $0.handover } }
        set { state.withLock { $0.handover = newValue } }
    }

    /// What the helper with pid `pid` may use of cmux; nil for nothing, or a pid that is no running helper's.
    public func grant(of pid: pid_t) -> ControlHelperPeer? { state.withLock { $0.running[pid]?.helper } }

    /// Its control requests so far, and how many of them were refused.
    public func calls(of pid: pid_t) -> (calls: Int, refused: Int) {
        state.withLock { ($0.running[pid]?.calls ?? 0, $0.running[pid]?.refused ?? 0) }
    }

    func insert(_ pid: pid_t) {
        state.withLock { if $0.running[pid] == nil { $0.running[pid] = Running() } }
    }

    /// The running helper `pid` may use `helper`'s level from now on (nil: nothing). Its open event streams end.
    func set(_ helper: ControlHelperPeer?, for pid: pid_t) {
        let changed: (@Sendable (pid_t) -> Void)? = state.withLock { state in
            guard state.running[pid] != nil, state.running[pid]?.helper != helper else { return nil }
            state.running[pid]?.helper = helper
            return state.onChange
        }
        guard let changed else { return }
        Self.log.notice("helper pid \(pid, privacy: .public) (\(helper?.id ?? "-", privacy: .public)): access \(helper?.access.rawValue ?? "none", privacy: .public)")
        changed(pid)
    }

    func remove(_ pid: pid_t) {
        // Its event streams, and those of what it started, end with it.
        let ended = state.withLock { $0.running.removeValue(forKey: pid)?.helper != nil ? $0.onChange : nil }
        ended?(pid)
    }

    private func record(_ pid: pid_t, method: String, refusal: String?) {
        state.withLock { state in
            state.running[pid]?.calls += 1
            if refusal != nil { state.running[pid]?.refused += 1 }
        }
    }
}

/// One started helper's end: its exit watcher marks it, so a late kill never signals a pid the system reused.
nonisolated final class RemoteLayerHelperEnding: Sendable {
    let pid: pid_t
    private let ended = Mutex(false)

    init(pid: pid_t) {
        self.pid = pid
    }

    var hasEnded: Bool { ended.withLock { $0 } }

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
