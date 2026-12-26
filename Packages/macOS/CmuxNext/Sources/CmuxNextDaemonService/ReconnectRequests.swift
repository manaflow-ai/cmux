import CmuxNextCompat

/// ``DaemonService/reconnectNow()`` calls for a link-following service's waits: each attempt consumes
/// the ones made before it, so a Reconnect that recovered an earlier drop doesn't also retry a later
/// incompatible daemon.
nonisolated final class ReconnectRequests: Sendable {
    private let counts = Mutex((made: UInt64(0), consumed: UInt64(0)))
    /// A request no attempt has consumed yet.
    var pending: Bool { counts.withLock { $0.made != $0.consumed } }
    func note() { counts.withLock { $0.made &+= 1 } }
    func consume() { counts.withLock { $0.consumed = $0.made } }
}
