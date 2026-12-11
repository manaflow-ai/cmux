extension SSHConnectionMachine.Status {
    /// What Reconnect does for a link in this status.
    /// Reconnect never restarts a running link client: the link is the only layer that redials, and
    /// it is started again only when its process exited (cmuxterm-hq#7766).
    public enum ReconnectStep: Equatable, Sendable { case connect, reconnectDaemon, wake, newAttempt, nothing }

    /// What Reconnect does for a link in this status whose daemon startup is connected
    /// (`daemonConnected`) and whose daemon handshake failed (`daemonFailed`). `daemonDown`: the
    /// daemon connection dropped and waits for an event; on a connected link a Reconnect wakes that
    /// connection's wait, over the same link client and with no new startup attempt (HQ #4877 G4).
    /// `daemonEstablished`: the machine has a daemon connection that connected once. It recovers inside
    /// that connection, so no didConnect would cancel a new startup deadline: whatever the link's
    /// status (connecting during a restart probe, reconnecting, failed), Reconnect only wakes it.
    public func reconnectStep(daemonConnected: Bool, daemonFailed: Bool, daemonDown: Bool = false,
                              daemonEstablished: Bool = false) -> ReconnectStep {
        if daemonEstablished { return self == .connected && !daemonDown ? .nothing : .wake }
        switch self {
        case .offline, .unreachable, .failed:
            // These failures leave the gate open for automatic backoff, so a user
            // Retry must start a fresh attempt rather than only waking the loop.
            return .connect
        case .connected:
            // A healthy transport has no reconnect to perform. If only the daemon
            // handshake failed, retry that daemon attempt explicitly; otherwise a
            // plain Reconnect must not arm a timeout on a live connection.
            return daemonFailed ? .reconnectDaemon : daemonDown ? .wake : .nothing
        case .reconnecting where daemonConnected:
            // A transient interruption under an established daemon connection: the link may
            // recover with its socket and connection intact, and no didConnect would then cancel
            // a new startup deadline. Only wake the link.
            return .wake
        default:
            return .newAttempt
        }
    }

    /// Whether the link reaching this status may let the daemon connection's waiting attempt succeed:
    /// the link reports connected again, or its process exited (`.linkLost`), so the next attempt's
    /// ``SSHMachineLink/socketPath()`` starts it once more. The link is the only layer that redials
    /// (cmuxterm-hq#7766); the daemon connection waits for this instead of a timer.
    public func wakesDaemon(after previous: SSHConnectionMachine.Status) -> Bool {
        switch self {
        case .connected: true
        case .connecting: previous == .connected || previous == .reconnecting
        default: false
        }
    }

    /// ``wakesDaemon(after:)`` for a report that may carry a session renewal (`renewed`: the machine's
    /// ``SSHConnectionMachine/renewals`` changed since the last report). The same status wakes only for a renewal
    /// that leaves the link connected: the daemon lost the last session and the link opened a new one on the same
    /// socket, so the daemon connection attaches the same terminals again at once (the status did not change).
    public func wakesDaemon(after previous: SSHConnectionMachine.Status, renewed: Bool) -> Bool {
        self == previous ? renewed && self == .connected : wakesDaemon(after: previous)
    }
}
