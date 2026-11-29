public import CmuxNextCloud
public import Foundation

extension AcpmuxEnvironment {
    /// This Mac's connections in order (`_acpmux/connections`, cmux-tui/docs/model-connections.md), for
    /// Cloud first use (``CloudSetup``); nil when no daemon answers or it predates the method. Never
    /// starts a daemon.
    fileprivate nonisolated func cloudCredentialConnections(deadline: Duration?) async -> CloudAgentCredentials.ConnectionState? {
        guard let result = try? await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/connections", deadline: deadline),
              let rows = result["connections"] as? [[String: Any]] else { return nil }
        return .init(connections: rows.compactMap(CloudSetup.Connection.init(json:)),
                     disconnected: result["disconnected_credentials"] as? [String: [String]] ?? [:])
    }

    /// Reads a connection's launch credential as the person. Only a typed refusal
    /// reason crosses to the UI when acpmux denies the read. Each way the read can fail on this Mac's side
    /// has its own reason (``CloudAgentCredentials/Failure/personLineClosed`` and the two after it), so a
    /// start that fails here names which one: production probes on 2026-11-29 failed 20 in a row with only
    /// "The connection is temporarily unavailable" and no way to tell these apart.
    @MainActor public func connectionCredential(id: String, model: String? = nil) async throws -> Data {
        guard let line = await AcpmuxPersonLine.open(self) else {
            throw CloudAgentCredentials.Failure.refused(reason: CloudAgentCredentials.Failure.personLineClosed)
        }
        defer { line.close() }
        var params = ["id": id]
        params["model"] = model
        guard line.isPerson else { throw CloudAgentCredentials.Failure.refused(reason: CloudAgentCredentials.Failure.notPerson) }
        guard let reply = await line.call("_acpmux/connections/credential", params) else {
            if let reason = line.lastErrorReason {
                throw CloudAgentCredentials.Failure.refused(reason: reason)
            }
            throw CloudAgentCredentials.Failure.refused(reason: CloudAgentCredentials.Failure.noReply)
        }
        return try JSONSerialization.data(withJSONObject: reply)
    }
}

extension AcpmuxHost {
    /// Joins the Settings startup path and gives readiness plus the connection read five seconds
    /// together. Cancellation ends only this caller's wait on shared daemon startup.
    public func readyCloudConnections() async -> [CloudSetup.Connection]? {
        await readyCloudCredentialConnections()?.connections
    }

    package func readyCloudCredentialConnections() async -> CloudAgentCredentials.ConnectionState? {
        try? await withAgentPaneDeadline(.seconds(5), label: "cloud connections") {
            let environment = try await self.readyEnvironment()
            return await environment.cloudCredentialConnections(deadline: nil)
        }
    }
}

extension CloudAgentCredentials.Failure {
    /// This Mac's acpmux person line did not open (acpmux not running, or no socket).
    public static let personLineClosed = "acpmux.person_line_closed"
    /// The line opened but acpmux did not prove it is the person's.
    public static let notPerson = "acpmux.not_person"
    /// acpmux answered the credential read with neither a credential nor a reason.
    public static let noReply = "acpmux.no_reply"

    /// A short code naming this failure, for a start's refusal to carry beside its words: the refusal's
    /// reason, or `credential.unavailable` for a connection this Mac could not give.
    public var reasonCode: String {
        switch self {
        case .refused(let reason): reason
        case .unavailable: "credential.unavailable"
        }
    }
}
