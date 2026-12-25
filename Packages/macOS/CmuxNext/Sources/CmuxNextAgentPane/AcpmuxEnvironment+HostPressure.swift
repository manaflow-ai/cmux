public import Foundation

extension AcpmuxEnvironment {
    /// Returns a reusable host-pressure reader backed by an owned ``AcpmuxStatusSession``
    /// so repeated polls share one initialized Unix socket and send `hostPressure: true`.
    public nonisolated func hostPressureReader(
        deadline: Duration = AcpmuxEnvironment.answerDeadline
    ) -> @Sendable () async -> Data? {
        let session = AcpmuxStatusSession(socketPath: socketPath)
        return { await self.hostPressure(session: session, deadline: deadline) }
    }

    /// This daemon's host budget verdict (`host_pressure` of `_acpmux/status`,
    /// cmux-tui host_pressure.rs) as JSON, or nil when no daemon answers or it
    /// reports none (an older daemon). It never starts a daemon.
    /// Passes `hostPressure: true` so newer daemons skip peers/disk/agents (~97% smaller);
    /// older daemons ignore the param and return full status. Reuses `session` when provided.
    @concurrent public nonisolated func hostPressure(session: AcpmuxStatusSession? = nil,
                                                     deadline: Duration = AcpmuxEnvironment.answerDeadline) async -> Data? {
        let result: [String: Any]?
        if let session {
            result = try? await session.call(method: "_acpmux/status", params: ["hostPressure": true], deadline: deadline)
        } else {
            result = try? await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/status",
                                                        params: ["hostPressure": true], deadline: deadline)
        }
        guard let result, let verdict = result["host_pressure"], JSONSerialization.isValidJSONObject(verdict) else { return nil }
        return try? JSONSerialization.data(withJSONObject: verdict)
    }

    /// Stops a session's agent process and keeps the session to resume
    /// (`_acpmux/kill` without purge, `acpmux session stop`).
    @concurrent public nonisolated func stopSession(id: String, deadline: Duration = .seconds(5)) async throws {
        _ = try await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/kill",
                                              params: ["sessionId": id, "purge": false], deadline: deadline)
    }
}
