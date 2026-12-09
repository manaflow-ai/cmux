import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import os

/// One host daemon's `url-open` feed: this connection subscribes to the daemon's own terminals
/// (`url-open-subscribe`, again after each reconnect and when its terminals change) and hands
/// each `url-open` event to `request`. No timer: it follows the store.
@MainActor
final class HostURLOpenSubscription {
    /// The daemon takes at most this many terminals in one subscription.
    static let maxTerminals = 256

    private struct Want: Equatable {
        var connected: Bool
        var terminals: [String]
    }

    let daemon: DaemonService
    private let request: @MainActor (_ requestID: String, _ terminal: String, _ url: String) -> Void
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "host-url-open")
    private var sideEvents: UInt64?
    private var observation: Task<Void, Never>?
    /// The epoch and terminals the daemon took last; a new epoch (a reconnect) subscribes again.
    private var sent: (epoch: Int, terminals: [String])?

    init(daemon: DaemonService,
         request: @escaping @MainActor (_ requestID: String, _ terminal: String, _ url: String) -> Void) {
        self.daemon = daemon
        self.request = request
    }

    func start() {
        guard observation == nil else { return }
        let store = daemon.store
        sideEvents = store.sideEvents.subscribe { [weak self] event in
            guard case .unknown(let name, let payload) = event, name == "url-open" else { return }
            guard let id = payload["request_id"]?.stringValue, let terminal = payload["terminal_id"]?.stringValue,
                  let url = payload["url"]?.stringValue else { return }
            self?.request(id, terminal, url)
        }
        // task-owner: follows the store's connection and terminals for the subscription's life; cancelled in stop()
        observation = Task { [weak self] in
            for await want in ObservationStream({ Self.want(store) }) {
                self?.subscribe(want)
            }
        }
    }

    func stop() {
        observation?.cancel()
        observation = nil
        if let sideEvents { daemon.store.sideEvents.unsubscribe(sideEvents) }
        sideEvents = nil
        sent = nil
    }

    private static func want(_ store: DaemonStore) -> Want {
        let terminals = store.workspaces.flatMap(\.terminalResourceIDs).sorted()
        return Want(connected: store.isConnected, terminals: Array(terminals.prefix(maxTerminals)))
    }

    private func subscribe(_ want: Want) {
        guard want.connected, let connection = daemon.connection else {
            sent = nil
            return
        }
        let epoch = daemon.store.connectionEpoch
        if let sent, sent.epoch == epoch, sent.terminals == want.terminals { return }
        if sent == nil, want.terminals.isEmpty { return }
        sent = (epoch, want.terminals)
        let terminals = want.terminals
        // task-owner: one request; a failure waits for the next change or reconnect
        Task { [weak self, logger] in
            do {
                _ = try await connection.request(URLOpenSubscribeRequest(terminalIDs: terminals))
            } catch {
                // An older daemon has no url-open-subscribe; its host has no opener either.
                logger.info("url-open-subscribe failed: \(String(describing: error), privacy: .public)")
                if self?.sent?.terminals == terminals { self?.sent = nil }
            }
        }
    }
}
