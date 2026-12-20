/// Narrow recovery surfaces of `DaemonRecovery` and `DaemonService` for `CmuxNextDaemonRecovery`.
@MainActor public protocol DaemonRecovering: AnyObject, Sendable {
    var canRetry: Bool { get }; var offersRestart: Bool { get }; var isRestarting: Bool { get }
    var startFailure: DaemonStartFailure? { get }; var startFailurePersists: Bool { get }; var requestedRestartFailed: Bool { get }
    var restartFailure: String? { get }; var restoring: RestoreProgressReport? { get }; nonisolated var restartsUnresponsiveOwner: @Sendable () -> Bool { get set }
    var refusalCopy: DaemonRecoveryRefusalCopy { get }; func retryNow(); @discardableResult func restart(automatic: Bool) async -> Bool
}

/// Refusal copy hooks supplied by `DaemonService` (`RefusalStrings`) so `CmuxNextDaemonRecovery` does not import `CmuxNextDaemonService`.
public typealias DaemonRecoveryRefusalCopy = (diskFull: @Sendable () -> String, daemonRestoreTimedOut: @Sendable () -> String, restartToUpdateDaemon: @Sendable () -> String, restoringSessions: @Sendable (UInt64) -> String, describe: @Sendable (any Error) -> String)

@MainActor public protocol DaemonRecoveryTarget: AnyObject, Sendable {
    var startup: DaemonStartupState { get }; var store: DaemonStore { get }; var recoveryTarget: any DaemonRecovering { get }
}
