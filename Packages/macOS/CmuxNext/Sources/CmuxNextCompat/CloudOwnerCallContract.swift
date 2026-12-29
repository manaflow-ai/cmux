public import Foundation

/// Opaque machine I/O carrier passed through `FeedOwnerCall` without importing `CmuxNextCloud`.
public protocol CloudOwnerMachineIOProviding: Sendable {}

/// Narrow owner daemon caller used by `FeedOwnerCall` (`cloud.owner.op`).
public protocol CloudOwnerDaemonCalling: Sendable {
    @concurrent func ownerOp(_ args: [String: any Sendable], timeout: Duration) async throws -> Data
    func isNotSignedInError(_ error: any Error) -> Bool
}

/// Cloud configuration contract used by `FeedOwnerCall`.
public protocol CloudOwnerCallConfiguration: Sendable {
    func checkOwnerBuildSpace() throws
    func makeOwnerDaemon(
        baseURL: URL,
        credential: @escaping @Sendable () async throws -> String,
        teamID: @escaping @Sendable () async -> String?,
        machineIO: (any CloudOwnerMachineIOProviding)?,
        run: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)?
    ) -> any CloudOwnerDaemonCalling
}
