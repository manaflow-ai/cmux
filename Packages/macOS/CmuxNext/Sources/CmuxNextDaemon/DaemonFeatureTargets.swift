/// Narrow surfaces of `DaemonService` for `CmuxNextAppHealth` and `CmuxNextAgentUpdates`.
@MainActor public protocol DaemonHealthTarget: AnyObject, Sendable {
    var store: DaemonStore { get }; var health: DaemonHealthSink { get }; var connection: DaemonConnection? { get }; var isDaemonNotAnswering: Bool { get }
    func setHoldsReplace(_ holds: @escaping @Sendable () -> Bool); func retryRecoveryNow(); func reconnectNow(); func ensurePageListenerReady() async -> Bool; func endpoint() async throws -> DaemonEndpoint
}

@MainActor public protocol AgentUpdateDaemonTarget: AnyObject, Sendable {
    var machineID: String { get }; var isPolicyBlocked: Bool { get }; var store: DaemonStore { get }; var connection: DaemonConnection? { get }; var identity: DaemonIdentity? { get }
}
