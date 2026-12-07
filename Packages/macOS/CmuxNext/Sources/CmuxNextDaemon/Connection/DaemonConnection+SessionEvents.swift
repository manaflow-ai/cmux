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

    /// The daemon ended the event subscription of connection `serial` with `overflow` (this client
    /// fell behind its 4,096-event mailbox) and kept the socket open: without a new `subscribe` the
    /// store heard no event again while every request still answered (workspaces closed by the
    /// daemon stayed in their windows, splits on them failed). A failure leaves it to the
    /// connection: a dropped socket reconnects and subscribes in its handshake.
    func resubscribe(serial: UInt64) async {
        guard isReady, self.serial == serial, configuration.role != .pageRelay else { return }
        do {
            _ = try await request(SubscribeRequest(treeEvents: configuration.treeEvents))
        } catch {
            logger.error("resubscribe after overflow failed: \(String(describing: error), privacy: .public)")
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
