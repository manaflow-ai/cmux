import os

/// Validates one transport before its immutable ready session is admitted.
struct DaemonHandshake {
    let configuration: DaemonConnectionConfiguration
    let logger: Logger

    func run(on transport: LineTransport) async throws -> (DaemonIdentity, userOriginAllowed: Bool) {
        if configuration.role == .pageRelay { return (try await PageRelayHandshake.run(transport, configuration: configuration), false) }
        let handshake = await HandshakeLines.send(transport, configuration: configuration, logger: logger)
        let replies = handshake.lines
        let line = try replies[0].get().line
        let identity = try WireCoding.decodeResponse(IdentifyRequest.Response.self, from: line)
        DaemonLaunchTimings.shared.mark("daemon.identify_end")
        // Rust decides (HandshakeVerdict): any protocol in the window connects, capabilities gate features.
        switch HandshakeVerdict.refusal(identifyReply: line, required: configuration.requiredCapabilities) {
        case nil: break
        case let refusal? where refusal.isNewerOwnerRefusal:
            // A newer daemon that no longer speaks this app's protocol: never hand it off to the
            // older bundled build (that would downgrade its state); the app shows "update cmux".
            transport.close()
            throw refusal
        case .wrongApp(let app)?:
            transport.close()
            throw DaemonError.wrongApp(app)
        case let refusal?:
            throw await refuse(identity, refusal, on: transport)
        }
        for reply in replies.dropFirst() { _ = try reply.get() }
        return (identity, handshake.userOriginAllowed)
    }

    /// Closes `transport` and returns the error to throw for an incompatible owner. The app's
    /// connection to its local daemon first hands that owner off to the bundled build
    /// (`DaemonConnectionConfiguration.incompatibleOwner`), the same way as an owner of another
    /// build: it exits keeping its terminals and the retry reaches its successor. Only when no
    /// handoff began does `refusal` surface.
    private func refuse(_ identity: DaemonIdentity, _ refusal: DaemonError, on transport: LineTransport) async -> DaemonError {
        defer { transport.close() }
        guard let handOff = configuration.incompatibleOwner, await handOff(identity, transport) else { return refusal }
        logger.info("cmux-tui \(identity.pid) refused (\(refusal.description, privacy: .public)); handing it off to the bundled build")
        return .incompatibleOwnerHandedOff
    }
}
