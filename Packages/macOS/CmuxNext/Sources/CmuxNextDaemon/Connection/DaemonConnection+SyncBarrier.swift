extension DaemonConnection {
    /// Round-trip on the subscribed transport, then read its routed event sequence.
    /// Bound the wait by heartbeat silence, never by elapsed time under load (#32724).
    public func syncBarrierSequence() async throws -> UInt64? {
        guard let current = ready, daemonAnswering else { return nil }
        // Like the heartbeat, this read has no effect on the owner. It must neither
        // queue behind a handoff nor keep a handoff waiting after a silence verdict.
        let answered: Void? = try await heartbeat.untilSilent {
            _ = try await Self.perform(IdentifyRequest(), on: current.transport, timeout: nil)
        }
        // A successor's event count says nothing about this reply.
        guard answered != nil, ready?.serial == current.serial else { return nil }
        return current.eventSequence
    }

    /// A separate ensure can reach a healthy owner while this socket stays silent.
    /// Only retire the socket that missed the heartbeat. A fresh handshake and
    /// subscription follow through the ordinary reconnect path.
    package func reconnectIfSilent(probe: @Sendable () async -> Bool) async {
        guard let current = ready, readyLocalSocketPath != nil, !daemonAnswering,
              await probe(), !Task.isCancelled, ready?.serial == current.serial,
              !daemonAnswering, inFlight == 0 else { return }
        current.transport.closeIfOnlyIdentifiesPending()
    }
}
