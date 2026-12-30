import Foundation

/// Read-only lifecycle and connection signals forwarded from the local daemon to `CmuxNextAppHealth`
/// without coupling `CmuxNextAppHealth` to `CmuxNextDaemon`.
public enum AppHealthDaemonSignal: Sendable, Equatable {
    case started
    case ready(pid: Int32)
    case exited
    case restoring
    case requestTimedOut
    case requestAnswered
    case pageListenerMissing
    case pageListenerReady
}

/// Narrow surface of the local session daemon observed and repaired by `CmuxNextAppHealth`.
@MainActor
public protocol AppHealthDaemonTarget: AnyObject, Sendable {
    var isDaemonConnected: Bool { get }
    var isDaemonNotAnswering: Bool { get }
    var daemonIdentityPID: Int32? { get }
    var daemonConnectCount: Int { get }
    func setHoldsReplace(_ holds: @escaping @Sendable () -> Bool)
    func bindHealthSignals(_ receiver: @escaping @Sendable (AppHealthDaemonSignal) -> Void)
    func hasRecentDaemonAnswer() -> Bool
    func retryRecoveryNow()
    func reconnectNow()
    func dropDaemonTransport() async -> Bool
    func ensurePageListenerReady() async -> Bool
    func daemonSocketPath() async -> String?
}
