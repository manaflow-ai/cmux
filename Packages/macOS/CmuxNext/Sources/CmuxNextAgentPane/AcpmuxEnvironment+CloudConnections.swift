public import CmuxNextCloud
public import Foundation
import os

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
    ///
    /// The line enrolls this app's own daemon when that instance does not take the proof (it restarted
    /// while the app ran, or no pane enrolled it yet), as Home and sign-in do
    /// (``AcpmuxPersonLine/connectEnrolling(_:)``). A plain open left such a daemon unproven, so every
    /// Cloud chat start read `.unavailable` and showed "The connection is temporarily unavailable"
    /// until the app relaunched; a retry of the same unproven read never passes.
    @MainActor public func connectionCredential(id: String, model: String? = nil) async throws -> Data {
        try await connectionCredential(id: id, model: model, enrollRetryDelays: AcpmuxPersonKey.enrollRetryDelays)
    }

    @MainActor func connectionCredential(id: String, model: String?, enrollRetryDelays: [Duration]) async throws -> Data {
        guard case .success(let line) = await AcpmuxPersonLine.connectEnrolling(self, enrollRetryDelays: enrollRetryDelays) else {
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
    /// Joins the Settings startup path, then reads the connections. Cancellation ends only this
    /// caller's wait on shared daemon startup.
    public func readyCloudConnections() async -> [CloudSetup.Connection]? {
        await readyCloudCredentialConnections()?.connections
    }

    /// How long the read waits for acpmux to be ready (``readyEnvironment()``): a loaded Mac's daemon is waited out,
    /// as the host's own lookup is (#28083). One 5 s deadline over readiness and the read together came back unread
    /// on a Mac at load 63-73 on 15 cores, though the read itself answers in tens of milliseconds, and the Cloud start
    /// that asked went on with no connection and ended "aren't routed through the Cloud service" (cmux#66059).
    nonisolated static let cloudConnectionsReadyWait: Duration = .seconds(30)
    /// The read's own deadline once acpmux is ready.
    nonisolated static let cloudConnectionsReadDeadline: Duration = .seconds(10)

    package func readyCloudCredentialConnections() async -> CloudAgentCredentials.ConnectionState? {
        let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")
        let began = ContinuousClock.now
        let environment: AcpmuxEnvironment
        do {
            environment = try await withAgentPaneDeadline(Self.cloudConnectionsReadyWait, label: "cloud connections ready") { try await self.readyEnvironment() }
        } catch {
            logger.error("cloud connections unread: acpmux not ready after \(began.duration(to: .now), privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
        let read = try? await withAgentPaneDeadline(Self.cloudConnectionsReadDeadline, label: "cloud connections") {
            await environment.cloudCredentialConnections(deadline: nil)
        }
        if read == nil { logger.error("cloud connections unread: the read failed or missed its deadline after \(began.duration(to: .now), privacy: .public)") }
        return read
    }
}

extension CloudAgentCredentials.Failure {
    /// This Mac's acpmux person line did not open (acpmux not running, or no socket).
    public static let personLineClosed = "acpmux.person_line_closed"
    /// The line opened but acpmux did not prove it is the person's.
    public static let notPerson = "acpmux.not_person"
    /// acpmux answered the credential read with neither a credential nor a reason.
    public static let noReply = "acpmux.no_reply"
}
