import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
public import CmuxNextSettings
import Foundation
import os

/// Pages that a program on a remote computer (an SSH host, a paired server, any daemon of the app
/// that is not this Mac's) asks the person's Mac to open (scenario S10): the host daemon gives its
/// terminals a `BROWSER` that sends `url-open`; this app hears it for that daemon's terminals only
/// (``HostURLOpenSubscription``) and opens the page beside the sender's terminal through the app's
/// ``HostURLOpenHost``, so a `localhost` page loads from the sender's computer. The request names no
/// computer; the app uses the daemon it came from.
///
/// The Rust rule (``HostURLOpenDecision``) decides from facts only this app holds: the person's
/// last key in the sender's tab on this Mac, how many pages that terminal opened in the last
/// minute here, and whether the daemon forwards loopback. A held page shows a toast with Open;
/// nothing opens on This Mac's own loopback, and a library or daemon without the rule opens nothing.
@MainActor
final class HostURLOpens {
    /// The window of ``HostURLOpenDecision``'s `recentOpens`.
    static let window: Duration = .seconds(60)
    /// Requests kept for `debug.host_open.state`.
    static let maxRecords = 32
    /// Tabs `debug.host_open.attend` marked, at most.
    static let maxAttended = 16

    /// Its owner (``RemoteLocalhostService/hostOpens``).
    private weak var localhost: RemoteLocalhostService?
    private weak var sink: (any HostURLOpenHost)?
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "host-url-open")
    private var hosts: [ObjectIdentifier: HostURLOpenSubscription] = [:]
    private var observation: Task<Void, Never>?
    /// The last requests, newest last, for `debug.host_open.state` (host and port only, never a URL).
    private(set) var records: [HostURLOpenRecord] = []
    /// Tabs `debug.host_open.attend` marked as typed in, by `machine\ntab`.
    private var attended: [String: ContinuousClock.Instant] = [:]

    init(localhost: RemoteLocalhostService) {
        self.localhost = localhost
    }

    /// Follows every remote daemon of the app (once).
    func start(_ sink: any HostURLOpenHost) {
        guard observation == nil else { return }
        self.sink = sink
        // task-owner: follows the list of remote daemons for the app's life
        observation = Task { [weak self] in
            for await ids in ObservationStream({ [weak self] in self?.remoteDaemons().map(ObjectIdentifier.init) ?? [] }) {
                self?.follow(ids)
            }
        }
    }

    private func remoteDaemons() -> [DaemonService] {
        localhost?.machines.daemons.filter { !$0.isLocal } ?? []
    }

    private func follow(_ ids: [ObjectIdentifier]) {
        for (id, host) in hosts where !ids.contains(id) {
            host.stop()
            hosts[id] = nil
        }
        for daemon in remoteDaemons() where hosts[ObjectIdentifier(daemon)] == nil {
            let key = ObjectIdentifier(daemon)
            let host = HostURLOpenSubscription(daemon: daemon) { [weak self] id, terminal, url in
                self?.answer(id, terminal: terminal, url: url, daemonID: key)
            }
            hosts[key] = host
            host.start()
        }
    }

    /// Claims the request, decides and answers. A request another frontend claimed is left alone.
    private func answer(_ id: String, terminal: String, url text: String, daemonID: ObjectIdentifier) {
        guard let connection = hosts[daemonID]?.daemon.connection else { return }
        // task-owner: one claim and one result, bounded by the daemon's own five-second deadline
        Task { [weak self] in
            let claim = try? await connection.request(URLOpenClaimRequest(requestID: id))
            guard claim?["claimed"]?.boolValue == true else { return }
            let opened = self?.act(on: text, terminal: terminal, daemonID: daemonID) ?? false
            _ = try? await connection.request(URLOpenResultRequest(requestID: id, opened: opened))
        }
    }

    /// What the rule says for `text` from `terminal`, done; true only when a page opened.
    private func act(on text: String, terminal: String, daemonID: ObjectIdentifier) -> Bool {
        guard let host = hosts[daemonID] else { return false }
        let daemon = host.daemon
        let url = URL(string: text)
        var record = HostURLOpenRecord(machine: daemon.machineID, terminal: terminal, url: url)
        defer { remember(record) }
        guard let sink, let localhost, let url, let tab = daemon.store.tab(terminalResource: ResourceID(rawValue: terminal)) else { return false }
        let now = ContinuousClock.now
        // Loopback reaches the sender's computer only on its forward, in a Chromium tab, with the workspace's
        // remote localhost on: else a loopback page would load this Mac's own, so the rule refuses it.
        let route = localhost.route(for: tab, engine: .cef, url: url)
        let forward = if case .machine = route { true } else { false }
        guard let decision = HostURLOpenDecision.decide(
            url, attendedSecondsAgo: attendedSecondsAgo(machineID: daemon.machineID, tab: tab.id, now: now, sink: sink),
            recentOpens: host.recentOpens(terminal, since: now - Self.window),
            forward: forward) else {
            logger.error("host url-open refused: this app's rules library has no host_open op")
            record.outcome = "no-rule"
            return false
        }
        record.action = decision.action.rawValue
        record.reason = decision.reason
        logger.info("host url-open \(decision.action.rawValue, privacy: .public) (\(decision.reason, privacy: .public))")
        let machine = localhost.machineName(of: daemon), machineID = daemon.machineID, tabID = tab.id
        switch decision.action {
        case .open:
            let opened = sink.open(url: url, machineID: machineID, fromTerminal: terminal, tab: tabID)
            if opened { host.noteOpen(terminal, at: now) }
            record.outcome = opened ? "opened" : "not-opened"
            return opened
        case .hold:
            let message = HostURLOpenStrings.held(site: url.host ?? text, tab: tab.displayTitle, machine: machine)
            sink.holdHostOpen(message) { [weak self, weak host, weak sink] in
                let opened = sink?.open(url: url, machineID: machineID, fromTerminal: terminal, tab: tabID) == true
                if opened { host?.noteOpen(terminal, at: .now) }
                var click = HostURLOpenRecord(machine: machineID, terminal: terminal, url: url)
                (click.action, click.reason, click.outcome) = ("open", "clicked", opened ? "opened" : "not-opened")
                self?.remember(click)
            }
            record.outcome = "held"
            return false
        case .refuse:
            // Seen on screen, with the computer's name (why localhost is not that computer's): the person's program
            // waits on it.
            if decision.reason == "update" {
                sink.refuseHostOpen(localhost.badge(for: tab, url: url, engine: .cef)?.help ?? RemoteLocalhostStrings.helpUpdate(machine))
            }
            record.outcome = "refused"
            return false
        }
    }

    private func attendedSecondsAgo(machineID: String, tab: String, now: ContinuousClock.Instant, sink: any HostURLOpenHost) -> Double? {
        let marked = attended[machineID + "\n" + tab].map { (now - $0) / .seconds(1) }
        let typed = sink.attendedSecondsAgo(machineID: machineID, tab: tab)
        guard let marked else { return typed }
        return min(marked, typed ?? marked)
    }

    private func remember(_ record: HostURLOpenRecord) {
        records.append(record)
        if records.count > Self.maxRecords { records.removeFirst(records.count - Self.maxRecords) }
    }

    // MARK: Debug (`debug.host_open.*`, HostURLOpens+Debug.swift)

    /// Marks the tab of `terminal` (or tab `tab`) of computer `machineID` as typed in now. False when no
    /// remote daemon of the app has that machine or terminal.
    func attend(machineID: String, terminal: String?, tab: String?) -> Bool {
        guard let daemon = hosts.values.first(where: { $0.daemon.machineID == machineID })?.daemon,
              let tabID = tab ?? terminal.flatMap({ daemon.store.tab(terminalResource: ResourceID(rawValue: $0))?.id }) else { return false }
        if attended[machineID + "\n" + tabID] == nil, attended.count >= Self.maxAttended,
           let oldest = attended.min(by: { $0.value < $1.value })?.key {
            attended[oldest] = nil
        }
        attended[machineID + "\n" + tabID] = .now
        return true
    }

    /// The computers this app follows, by machine id.
    var followedMachines: [String] { hosts.values.map(\.daemon.machineID).sorted() }
}

/// One host-requested open as `debug.host_open.state` reports it: never the URL, only its host and port.
struct HostURLOpenRecord {
    let at = ContinuousClock.now
    let machine: String
    let terminal: String
    let host: String?
    let port: Int?
    var action: String?
    var reason: String?
    /// `opened`, `not-opened`, `held`, `refused`, `no-rule` (the app's library has no rule), or nil
    /// (no tab shows the terminal, or the URL does not parse).
    var outcome: String?

    init(machine: String, terminal: String, url: URL?) {
        self.machine = machine
        self.terminal = terminal
        host = url?.host
        port = url?.port ?? (url?.scheme?.lowercased() == "https" ? 443 : url?.scheme?.lowercased() == "http" ? 80 : nil)
    }
}

extension RemoteLocalhostService {
    /// ``follow(_:)``, and pages programs on remote computers ask for go to `sink` (``HostURLOpens``).
    public func follow(_ settings: SettingsController, opens sink: any HostURLOpenHost) {
        follow(settings)
        hostOpens.start(sink)
    }
}
