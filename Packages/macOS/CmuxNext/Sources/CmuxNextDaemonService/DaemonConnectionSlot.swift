import CmuxNextCompat
public import CmuxNextDaemon

/// A thread-safe view of the daemon connection for work that must not wait on
/// the app's main actor, such as the control socket's sync barrier.
public nonisolated final class DaemonConnectionSlot: Sendable {
    private let state = Mutex<DaemonConnection?>(nil)

    public init() {}

    public var value: DaemonConnection? { state.withLock { $0 } }

    public func set(_ connection: DaemonConnection?) { state.withLock { $0 = connection } }
}
