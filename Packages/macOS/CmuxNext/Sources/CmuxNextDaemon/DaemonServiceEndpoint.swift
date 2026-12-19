public typealias DaemonCommandBody = @Sendable (isolated DaemonConnection) async throws -> Void

/// The narrow surface of a live daemon service (`DaemonService`) needed by
/// feature targets (`CmuxNextPhoneAccess`, `CmuxNextStash`) that only inspect
/// the daemon's connection, identity, locality, and advertised capabilities.
@MainActor
public protocol DaemonServiceEndpoint: AnyObject {
    var store: DaemonStore { get }
    var isLocal: Bool { get }
    var connection: DaemonConnection? { get }
    var identity: DaemonIdentity? { get }
    var notConnectedReason: String? { get }
    var daemonConnectingMessage: String { get }
    func supports(_ capability: String) -> Bool
    func missingCapabilityMessage(_ capability: String) -> String
    func describeFailure(_ error: any Error) -> String
    func send(_ label: String, _ body: @escaping DaemonCommandBody)
    @discardableResult
    func appliedThroughReply(on connection: DaemonConnection, after label: String) async -> Bool
}
