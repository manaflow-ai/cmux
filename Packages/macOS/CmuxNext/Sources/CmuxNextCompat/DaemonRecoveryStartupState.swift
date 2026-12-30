/// Classified startup unavailability handed to `DaemonConnectingView`.
public nonisolated struct DaemonRecoveryUnavailable: Sendable {
    public enum Reason: Sendable, Equatable {
        case sessionRestoreTimedOut
        case binaryNotFound
        case unsupportedProtocol
        case describeError(fallback: String)
        case endpointBlocked(String)
        case permanent
        case retrying
    }

    public var reason: Reason
    public var error: any Error & Sendable
    public var details: String

    public init(reason: Reason, error: any Error & Sendable, details: String) {
        self.reason = reason
        self.error = error
        self.details = details
    }
}

/// Startup state contract observed by `DaemonConnectingView`, conformed by `DaemonStartupState` in `CmuxNextDaemon`.
public nonisolated protocol DaemonRecoveryStartupState: Sendable {
    var recoveryUnavailable: DaemonRecoveryUnavailable? { get }
}
