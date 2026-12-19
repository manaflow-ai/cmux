/// Sync uses a read-only round trip on the subscribed transport. The heartbeat
/// bounds it by silence, never by elapsed time under load (#32724). An independent
/// probe can prove the owner reachable while the app socket alone stays silent.
extension DaemonConnection {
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

    /// Retire only the socket that missed the heartbeat. Normal reconnect resubscribes.
    package func reconnectIfSilent(probe: @Sendable () async -> Bool) async {
        guard let current = ready, readyLocalSocketPath != nil, !daemonAnswering,
              await probe(), !Task.isCancelled, ready?.serial == current.serial,
              !daemonAnswering, inFlight == 0 else { return }
        current.transport.closeIfOnlyIdentifiesPending()
    }
}
