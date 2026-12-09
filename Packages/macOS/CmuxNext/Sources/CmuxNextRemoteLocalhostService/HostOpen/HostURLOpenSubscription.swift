import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import os

/// One remote computer's `url-open` feed: this connection subscribes to the daemon's own terminals
/// (`url-open-subscribe`, again after each reconnect and when its terminals change) and hands each
/// `url-open` event to `request`. Each workspace's terminals come from their own observation
/// (``ObservedItemsFeed``), so one new tab looks at its workspace only, never every terminal of the
/// session. No timer: it follows the store, as the clipboard-read broker does.
@MainActor
final class HostURLOpenSubscription {
    /// The daemon takes at most this many terminals in one subscription.
    static let maxTerminals = 256

    let daemon: DaemonService
    private let request: @MainActor (_ requestID: String, _ terminal: String, _ url: String) -> Void
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "host-url-open")
    private var sideEvents: UInt64?
    private var feed: ObservedItemsFeed<WorkspaceModel, [String]>?
    private var connectionWatch: Task<Void, Never>?
    /// Every terminal of the daemon's workspaces, sorted, each once.
    private var shown: [String] = []
    /// How many workspace lists name each shown terminal.
    private var shownCounts: [String: Int] = [:]
    /// The first ``maxTerminals`` of `shown`: what the daemon should hold.
    private var desired: [String] = []
    /// The set the daemon took on this connection; nil before.
    private var acknowledged: [String]?
    /// The live connection's epoch; nil while disconnected.
    private var connection: Int?
    private var subscribing: Task<Void, Never>?
    /// When each shown terminal opened a page here. An entry ends with its terminal.
    private var opens: [String: [ContinuousClock.Instant]] = [:]

    init(daemon: DaemonService,
         request: @escaping @MainActor (_ requestID: String, _ terminal: String, _ url: String) -> Void) {
        self.daemon = daemon
        self.request = request
    }

    func start() {
        guard feed == nil else { return }
        let store = daemon.store
        sideEvents = store.sideEvents.subscribe { [weak self] event in
            guard case .unknown(let name, let payload) = event, name == "url-open" else { return }
            guard let id = payload["request_id"]?.stringValue, let terminal = payload["terminal_id"]?.stringValue,
                  let url = payload["url"]?.stringValue else { return }
            self?.request(id, terminal, url)
        }
        let feed = ObservedItemsFeed<WorkspaceModel, [String]>(
            list: { [weak store] in store?.workspaces },
            // By object: a workspace the store replaced is a new model.
            id: { "\(ObjectIdentifier($0))" }, item: { $0.terminalResourceIDs },
            update: { [weak self] update in self?.take(update) })
        self.feed = feed
        feed.start()
        // task-owner: follows the connection for the subscription's life; cancelled in stop(). The epoch
        // changes on every reconnect, which subscribes again.
        connectionWatch = Task { [weak self] in
            for await live in ObservationStream({ ObservationTrigger(store.isConnected ? store.connectionEpoch : nil) }) {
                self?.setConnection(live.value)
            }
        }
    }

    func stop() {
        connectionWatch?.cancel()
        connectionWatch = nil
        feed?.stop()
        feed = nil
        subscribing?.cancel()
        subscribing = nil
        if let sideEvents { daemon.store.sideEvents.unsubscribe(sideEvents) }
        sideEvents = nil
        connection = nil
        acknowledged = nil
        opens = [:]
    }

    // MARK: Opens per terminal

    /// How many pages terminal `terminal` opened here since `since`.
    func recentOpens(_ terminal: String, since: ContinuousClock.Instant) -> Int {
        let kept = (opens[terminal] ?? []).filter { $0 >= since }
        opens[terminal] = kept.isEmpty ? nil : kept
        return kept.count
    }

    /// Terminal `terminal` opened a page at `now`; kept only while the terminal is shown.
    func noteOpen(_ terminal: String, at now: ContinuousClock.Instant) {
        guard shownCounts[terminal] != nil else { return }
        opens[terminal, default: []].append(now)
    }

    // MARK: Terminals

    private func take(_ update: ObservedItemsFeed<WorkspaceModel, [String]>.Update) {
        switch update {
        case .items(let workspaces):
            var counts: [String: Int] = [:]
            for terminal in workspaces.joined() { counts[terminal, default: 0] += 1 }
            shownCounts = counts
            shown = counts.keys.sorted()
            opens = opens.filter { counts[$0.key] != nil }
        case .item(let change):
            changeTerminals(removing: change.old, adding: change.new)
        }
        desire()
    }

    /// One workspace's terminals changed from `old` to `new`: only those terminals are looked at.
    private func changeTerminals(removing old: [String], adding new: [String]) {
        for terminal in new { shownCounts[terminal, default: 0] += 1 }
        for terminal in old {
            guard let count = shownCounts[terminal] else { continue }
            shownCounts[terminal] = count > 1 ? count - 1 : nil
        }
        for terminal in Set(old).union(new) {
            let place = Self.place(of: terminal, in: shown)
            let listed = shown.dropFirst(place).first == terminal
            if shownCounts[terminal] != nil, !listed {
                shown.insert(terminal, at: place)
            } else if shownCounts[terminal] == nil {
                if listed { shown.remove(at: place) }
                opens[terminal] = nil
            }
        }
    }

    /// The first index of sorted `terminals` whose terminal is not before `terminal` (a binary search).
    private static func place(of terminal: String, in terminals: [String]) -> Int {
        var low = 0
        var high = terminals.count
        while low < high {
            let middle = (low + high) / 2
            guard let at = terminals.dropFirst(middle).first else { break }
            if at < terminal { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func desire() {
        let first = shown.prefix(Self.maxTerminals)
        if !first.elementsEqual(desired) { desired = Array(first) }
        pump()
    }

    // MARK: Subscription

    private func setConnection(_ epoch: Int?) {
        guard epoch != connection else { return }
        connection = epoch
        acknowledged = nil
        subscribing?.cancel()
        subscribing = nil
        pump()
    }

    private func pump() {
        guard let epoch = connection, subscribing == nil, desired != acknowledged,
              let connection = daemon.connection else { return }
        // A first subscription with no terminals has nothing to say.
        if acknowledged == nil, desired.isEmpty { return }
        let terminals = desired
        // task-owner: one request; cancelled by a new connection or stop(). A failure waits for the next
        // change or reconnect, never a timer.
        subscribing = Task { [weak self, logger] in
            do {
                _ = try await connection.request(URLOpenSubscribeRequest(terminalIDs: terminals))
                self?.subscribed(terminals, epoch: epoch)
            } catch {
                // An older daemon has no url-open-subscribe; its host has no opener either.
                logger.info("url-open-subscribe failed: \(String(describing: error), privacy: .public)")
                if self?.connection == epoch { self?.subscribing = nil }
            }
        }
    }

    private func subscribed(_ terminals: [String], epoch: Int) {
        guard epoch == connection else { return }
        subscribing = nil
        acknowledged = terminals
        pump()
    }
}
