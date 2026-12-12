import Foundation

/// The `session.events` stream that carries the daemon's state resources
/// (closed history, workspace status, ephemeral workspaces, screen metadata
/// and groups, tab records, terminal progress) to `DaemonStore.session`.
///
/// Opened after the handshake, without blocking it, when the daemon's
/// `identify` advertises `state-resources-v1`. Its lines arrive on the
/// control socket between the raw events and travel through the same
/// ordered event stream (`DaemonEvent.sessionState`). A stream that ends with
/// `gap` (the app fell behind) is opened again for a fresh snapshot.
extension DaemonConnection {
    /// True when this connection mirrors the state resources (it opens
    /// `session.events`); otherwise the store never learns about them.
    public nonisolated var mirrorsSessionState: Bool { configuration.sessionEvents }

    /// Opens `session.events` on connection `serial` when the daemon serves
    /// the state resources.
    func openSessionEvents(serial: UInt64) async {
        guard configuration.sessionEvents, isReady, self.serial == serial,
              identity?.supports(DaemonCapability.stateResources.rawValue) == true else { return }
        let id = SessionEventsWire.newStreamID()
        sessionStream = id
        do {
            _ = try await resourceRequest({ requestID in
                ResourceRequestEnvelope(id: requestID, operation: "session.events",
                                        params: ["stream_id": .string(id)], idempotencyKey: nil)
            }, as: SessionEventsWire.Opened.self)
        } catch {
            guard sessionStream == id else { return }
            sessionStream = nil
            // No stream: waiters for the first snapshot stop waiting.
            if let sequence = eventSequence() {
                yieldEvent(DaemonEventEnvelope(sequence: sequence, event: .sessionState(.ended(reason: "failed"))))
            }
        }
    }

    /// Drops the current socket only (app health's restart of a connection that stopped answering): the
    /// close reaches ``transportClosed(serial:reason:)``, which reconnects. Unlike ``close()``, it never
    /// stops the reconnect or finishes `events`.
    public func dropTransport() {
        if let ready { ready.transport.close() }
    }

    /// On the reader thread, for each event line of connection `serial`: an `overflow` (the daemon ended
    /// this subscription because the app fell behind, and keeps the socket) holds the gate and
    /// subscribes again before the store hears of it, so the resync it asks for comes after the new
    /// stream started and no event falls between the two. Later event lines wait in the gate; replies
    /// do not (they go to their requests). True when it took the event.
    nonisolated static func resubscribes(after envelope: DaemonEventEnvelope, serial: UInt64, gate: EventGate,
                                         on connection: DaemonConnection?,
                                         _ yield: @escaping @Sendable (DaemonEventEnvelope) -> Void) -> Bool {
        guard case .overflow(let reason) = envelope.event, let connection, gate.hold() else { return false }
        // task-owner: one paced subscribe request with the request deadline; a stale or failed one leaves this
        // gate to its dropped transport (the reconnect subscribes in its handshake, the store resyncs on it)
        Task {
            guard await connection.resubscribe(serial: serial, reason: reason) else { return }
            gate.open(first: envelope, yield)
        }
        return true
    }

    /// The daemon ended the event subscription of connection `serial` with `overflow` (this client
    /// fell behind its 4,096-event mailbox) and kept the socket open: without a new `subscribe` the
    /// store heard no event again while every request still answered (workspaces closed by the
    /// daemon stayed in their windows, splits on them failed). Subscribes again after the
    /// ``ResubscribePolicy`` wait; true when the new subscription started. A failed subscribe drops
    /// the socket, so the reconnect subscribes in its handshake: the store is never left deaf.
    func resubscribe(serial: UInt64, reason: String) async -> Bool {
        guard isReady, self.serial == serial, configuration.role != .pageRelay else { return false }
        let wait = resubscribePacer.next(at: .now)
        logger.notice("daemon ended the event subscription (\(reason, privacy: .public)); subscribing again in \(String(describing: wait), privacy: .public)")
        if wait > .zero {
            try? await clock.sleep(for: wait) // wakeup-allow: one paced wait per overflow in a row (ResubscribePolicy), never periodic
            guard isReady, self.serial == serial else { return false }
        }
        do {
            _ = try await request(SubscribeRequest(treeEvents: configuration.treeEvents), timeout: configuration.requestTimeout, on: serial)
            return true
        } catch {
            logger.error("subscribe after overflow failed, dropping the connection: \(String(describing: error), privacy: .public)")
            if self.serial == serial { dropTransport() }
            return false
        }
    }

    /// Routes stream lifecycle the reader saw: reopen a stream that ended
    /// with `gap`.
    func sessionStreamEvent(_ item: SessionStreamItem, serial: UInt64) async {
        guard self.serial == serial else { return }
        switch item {
        case .ended(let reason):
            sessionStream = nil
            if reason == "gap" { await openSessionEvents(serial: serial) }
        case .snapshot, .delta:
            break
        }
    }
}

/// Wire shapes of the `session.events` stream request.
enum SessionEventsWire {
    /// A fresh `stream_<32 hex>` id.
    static func newStreamID() -> String {
        "stream_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// The `session.events` reply.
    struct Opened: Decodable {
        var streamID: String
        enum CodingKeys: String, CodingKey { case streamID = "stream_id" }
    }
}
