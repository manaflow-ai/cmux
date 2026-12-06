public import Darwin

/// The agent pidprocess identity exposed to the host application.
public struct AgentPIDProcessIdentity: Equatable, Hashable, Sendable {
    /// The pid exposed to the host application.
    public let pid: pid_t
    /// The start seconds exposed to the host application.
    public let startSeconds: Int64
    /// The start microseconds exposed to the host application.
    public let startMicroseconds: Int64

    /// Creates a AgentPIDProcessIdentity with the supplied values.
    public init(pid: pid_t, startSeconds: Int64, startMicroseconds: Int64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    /// Reads a live process's birth timestamp, which distinguishes it from a
    /// later process that reused the same PID.
    ///
    /// A process owned by another user, such as the root `login` that heads
    /// every terminal's process group, still has a readable identity, so an
    /// unreadable identity means the process is gone rather than merely
    /// privileged.
    ///
    /// Zombies are rejected explicitly so a readable identity keeps meaning the
    /// process is running: callers such as session restore treat it as proof
    /// the agent is still alive.
    public init?(pid: pid_t) {
        guard let snapshot = Self.processSnapshot(pid: pid) else { return nil }
        self = snapshot.identity
    }

    /// Whether this process generation started strictly before `other`.
    public func started(before other: AgentPIDProcessIdentity) -> Bool {
        (startSeconds, startMicroseconds) < (other.startSeconds, other.startMicroseconds)
    }

    /// Reads identity and ancestry from one kernel snapshot so callers do not
    /// accidentally combine a reused pid with metadata from different process
    /// generations. Zombies are rejected just as in `init?(pid:)`.
    public static func processSnapshot(
        pid: pid_t
    ) -> (identity: AgentPIDProcessIdentity, parentPID: pid_t)? {
        guard let entry = processTableEntry(pid: pid), !entry.hasExited else { return nil }
        return (
            identity: AgentPIDProcessIdentity(
                pid: pid,
                startSeconds: entry.startSeconds,
                startMicroseconds: entry.startMicroseconds
            ),
            parentPID: entry.parentPID
        )
    }

    /// Whether the process has exited but has not yet been reaped.
    ///
    /// A zombie still holds a process-table row and still accepts signals, so
    /// `kill(pid, 0)` cannot distinguish it from a running process. It runs no
    /// code and can own no resources, so callers weighing whether a PID might
    /// still hold something read it as gone.
    public static func hasExitedWithoutReaping(pid: pid_t) -> Bool {
        processTableEntry(pid: pid)?.hasExited ?? false
    }

    /// One read of the process table, shared so a second reader cannot drift
    /// into different privilege or liveness behavior.
    private static func processTableEntry(
        pid: pid_t
    ) -> (startSeconds: Int64, startMicroseconds: Int64, parentPID: pid_t, hasExited: Bool)? {
        guard let entry = DarwinProcessTableEntry.read(pid: pid) else { return nil }
        return (entry.startSeconds, entry.startMicroseconds, entry.parentPID, entry.isZombie)
    }
}
