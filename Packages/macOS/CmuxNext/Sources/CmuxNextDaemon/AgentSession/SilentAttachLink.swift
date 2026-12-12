import os

/// What ``AgentSessionAttachClient`` does with its connection after a call on it moved no byte for
/// its timeout (cmux#74712).
///
/// The daemon answers `identify` before its command queue, so a busy daemon still answers it. When
/// it does not within ``probeLimit``, the link under the connection is gone while its socket stays
/// open: a Cloud machine that paused or dropped off its carrier, whose local socket the carrier
/// keeps. Such a connection is closed. Its attachment hears `connection_lost`, so the page
/// reconnects through the client's `reconnect` (which wakes or relinks the machine), and the next
/// call dials again. Kept, every later prompt went out on the dead connection and timed out the
/// same way, so a Cloud chat took no follow-up until the OS gave up on the socket.
enum SilentAttachLink {
    /// Longest the `identify` probe waits for its answer.
    static let probeLimit: Duration = .seconds(5)

    /// Probes `transport` after a call timed out at `timeout`; true when it answered nothing and was closed.
    static func closed(_ transport: LineTransport, after timeout: Duration, logger: Logger) async -> Bool {
        guard !transport.isClosed else { return false }
        let probe = min(timeout, probeLimit)
        if (try? await DaemonConnection.perform(IdentifyRequest(), on: transport, timeout: probe)) != nil { return false }
        guard !transport.isClosed else { return false }
        logger.info("agent attach connection answered nothing for \(String(describing: timeout), privacy: .public) nor an identify: closing it")
        transport.close()
        return true
    }
}
