public import CmuxNextCompat

@MainActor public protocol DaemonRecovering: CmuxNextCompat.DaemonRecoveryControlling {}
public typealias DaemonRecoveryRefusalCopy = CmuxNextCompat.DaemonRecoveryRefusalCopy

@MainActor public protocol DaemonRecoveryTarget: CmuxNextCompat.DaemonRecoveryNoticeTarget {
    var startup: DaemonStartupState { get }
    var store: DaemonStore { get }
    var recoveryTarget: any DaemonRecovering { get }
}

@MainActor
public extension DaemonRecoveryTarget {
    var daemonRecovery: any CmuxNextCompat.DaemonRecoveryControlling { recoveryTarget }
    var isDaemonRecoveryStartupConnected: Bool { startup == .connected }
    var isDaemonRecoveryStoreDisconnected: Bool {
        switch store.connectionState {
        case .connected, .connecting: false
        case .disconnected, .failed: true
        }
    }
}

extension DaemonStartupState: DaemonRecoveryStartupState {
    public var recoveryUnavailable: DaemonRecoveryUnavailable? {
        guard case .unavailable(let error) = self else { return nil }
        let reason: DaemonRecoveryUnavailable.Reason = switch error {
        case .sessionRestoreTimedOut: .sessionRestoreTimedOut
        case .binaryNotFound: .binaryNotFound
        case .unsupportedProtocol: .unsupportedProtocol
        case .missingCapabilities(let names):
            .describeError(fallback: DaemonCapability.isServedByBundledDaemon(names.first ?? "")
                ? "cmux’s background service is out of date. Quit and reopen cmux to update it."
                : "Not available in this version of cmux yet.")
        case .endpointBlocked(let text): .endpointBlocked(text)
        case .wrongApp, .invalidSessionName: .permanent
        default: DaemonStartup.shared.isPermanent(error) ? .permanent : .retrying
        }
        return DaemonRecoveryUnavailable(reason: reason, error: error, details: String(describing: error))
    }
}
