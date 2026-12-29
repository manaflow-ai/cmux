/// Refusal copy hooks supplied by `DaemonService` (`RefusalStrings`) so `CmuxNextDaemonRecovery` does not import `CmuxNextDaemonService` or `CmuxNextDaemon`.
public typealias DaemonRecoveryRefusalCopy = (
    diskFull: @Sendable () -> String,
    daemonRestoreTimedOut: @Sendable () -> String,
    restartToUpdateDaemon: @Sendable () -> String,
    restoringSessions: @Sendable (UInt64) -> String,
    describe: @Sendable (any Error) -> String
)

/// Narrow recovery surface of `DaemonRecovery` for `CmuxNextDaemonRecovery`.
@MainActor
public protocol DaemonRecoveryControlling: AnyObject, Sendable {
    var canRetry: Bool { get }
    var offersRestart: Bool { get }
    var isRestarting: Bool { get }
    var startFailure: DaemonStartFailure? { get }
    var startFailurePersists: Bool { get }
    var requestedRestartFailed: Bool { get }
    var restartFailure: String? { get }
    var restoring: RestoreProgressReport? { get }
    nonisolated var restartsUnresponsiveOwner: @Sendable () -> Bool { get set }
    var refusalCopy: DaemonRecoveryRefusalCopy { get }
    func retryNow()
    @discardableResult func restart(automatic: Bool) async -> Bool
}

/// Narrow daemon notice target for `CmuxNextDaemonRecovery` so it does not import `CmuxNextDaemon`.
@MainActor
public protocol DaemonRecoveryNoticeTarget: AnyObject, Sendable {
    var isDaemonRecoveryStartupConnected: Bool { get }
    var isDaemonRecoveryStoreDisconnected: Bool { get }
    var daemonRecovery: any DaemonRecoveryControlling { get }
}

