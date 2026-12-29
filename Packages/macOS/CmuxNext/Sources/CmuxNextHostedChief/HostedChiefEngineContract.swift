public import CmuxNextDaemon
public import Foundation

/// One request to the Cloud service as the signed-in user: the status and the body. Throws
/// ``HostedChiefBrainFailure/signedOut`` with no signed-in account, any other error when it was not reached.
public typealias HostedChiefBrainSend = @MainActor @Sendable (_ method: String, _ path: String, _ body: Data?) async throws -> (status: Int, body: Data)

/// Failure raised by ``HostedChiefBrainSend`` when no signed-in account is available.
public nonisolated enum HostedChiefBrainFailure: Error, Sendable {
    case signedOut
}

/// Refusal surfaced when setting up a Chief's computer is rejected by the Cloud service.
public nonisolated enum HomeChiefComputerSetUpRefusal: Error, Equatable, Sendable {
    /// The owner's Chiefs on their Mac hold as many computers as they may at once (`computer.local_limit`).
    case localLimit
    /// This server makes no computers (the route is not there, or it is not set up for them).
    case unavailable
}

/// Service-layer seam for the Chief home's local conversation owner (`ChiefConversationOwner` in
/// `CmuxNextHomeEngine`), so `HostedChiefMigration` reads its home paths and daemon connection without
/// depending on the ui-layer `CmuxNextHomeEngine`.
@MainActor
public protocol HostedChiefConversationOwning: AnyObject {
    var homeSession: String { get }
    var homeMuxHome: URL { get }
    var connection: DaemonConnection? { get }
    func supports(_ capability: String) -> Bool
}
