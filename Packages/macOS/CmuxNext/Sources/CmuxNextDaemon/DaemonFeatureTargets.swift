public import CmuxNextCompat

/// Narrow surfaces of `DaemonService` for `CmuxNextAppHealth` and `CmuxNextAgentUpdates`.
@MainActor public protocol DaemonHealthTarget: AppHealthDaemonTarget {
    var store: DaemonStore { get }
    var health: DaemonHealthSink { get }
    var connection: DaemonConnection? { get }
    func endpoint() async throws -> DaemonEndpoint
}

@MainActor public protocol AgentUpdateDaemonTarget: AnyObject, Sendable {
    var machineID: String { get }
    var isPolicyBlocked: Bool { get }
    var store: DaemonStore { get }
    var connection: DaemonConnection? { get }
    var identity: DaemonIdentity? { get }
}
