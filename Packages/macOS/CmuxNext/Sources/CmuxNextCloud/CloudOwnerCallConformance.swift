public import CmuxNextCompat
public import Foundation

extension CloudMachineIO: CloudOwnerMachineIOProviding {}

extension CloudDaemon: CloudOwnerDaemonCalling {
    @concurrent public func ownerOp(_ args: [String: any Sendable], timeout: Duration) async throws -> Data {
        try await daemon("owner.op", args, timeout: timeout)
    }

    public func isNotSignedInError(_ error: any Error) -> Bool {
        if case CloudAPIError.notSignedIn = error { return true }
        return false
    }
}

extension CloudConfiguration: CloudOwnerCallConfiguration {
    public func checkOwnerBuildSpace() throws {
        try buildSpace.check()
    }

    public func makeOwnerDaemon(
        baseURL: URL,
        credential: @escaping @Sendable () async throws -> String,
        teamID: @escaping @Sendable () async -> String?,
        machineIO: (any CloudOwnerMachineIOProviding)?,
        run: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)?
    ) -> any CloudOwnerDaemonCalling {
        CloudDaemon.owner(
            baseURL: baseURL,
            credential: credential,
            teamID: teamID,
            machineIO: machineIO as? CloudMachineIO,
            run: run
        )
    }
}
