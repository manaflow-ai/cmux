import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextDaemonService
public import Foundation
import os

/// Pages that a program on an SSH host asks the person's Mac to open (scenario S10): the host
/// daemon gives its terminals a `BROWSER` that sends `url-open`; this app hears it for that
/// daemon's terminals only (``HostURLOpenSubscription``) and opens the page beside the sender's
/// terminal, as a Cmd-click there would, so a `localhost` page loads from the sender's computer.
/// The request names no computer; the app uses the daemon it came from.
///
/// The Rust rule (``HostURLOpenDecision``) decides from facts only this app holds: the person's
/// last key in the sender's tab on this Mac, how many pages that terminal opened in the last
/// minute here, and whether the daemon forwards loopback. A held page shows a notice with Open;
/// nothing opens on This Mac's own loopback, and a library or daemon without the rule opens nothing.
@MainActor
public final class HostURLOpens {
    public struct Environment {
        /// The daemons of the person's SSH machines, read in an observation.
        public var daemons: @MainActor () -> [DaemonService]
        /// Seconds since the person's last key in tab `tab` of machine `machine`; nil: none.
        public var attendedSecondsAgo: @MainActor (_ tab: String, _ machine: String) -> Double?
        /// Opens `url` in a cmux browser tab of machine `machine` beside tab `tab` (``MachineLinks``'s
        /// `open(_:machine:from:background:)`, the one entry for every opener); false when nothing opened.
        public var open: @MainActor (_ url: URL, _ machine: String, _ tab: String) -> Bool
        /// Shows `message` with an Open button that runs `open`.
        public var hold: @MainActor (_ message: String, _ open: @escaping @MainActor () -> Void) -> Void
        /// Shows `message` with no action (the person may not act on it).
        public var notice: @MainActor (_ message: String) -> Void

        public init(daemons: @escaping @MainActor () -> [DaemonService],
                    attendedSecondsAgo: @escaping @MainActor (_ tab: String, _ machine: String) -> Double?,
                    open: @escaping @MainActor (_ url: URL, _ machine: String, _ tab: String) -> Bool,
                    hold: @escaping @MainActor (_ message: String, _ open: @escaping @MainActor () -> Void) -> Void,
                    notice: @escaping @MainActor (_ message: String) -> Void) {
            self.daemons = daemons
            self.attendedSecondsAgo = attendedSecondsAgo
            self.open = open
            self.hold = hold
            self.notice = notice
        }
    }

    /// The window of ``HostURLOpenDecision``'s `recentOpens`.
    static let window: Duration = .seconds(60)
    /// Terminals whose recent opens are kept; past it the oldest entries go.
    static let maxTracked = 1024

    private let localhost: RemoteLocalhostService
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "host-url-open")
    private var environment: Environment?
    private var hosts: [ObjectIdentifier: HostURLOpenSubscription] = [:]
    /// When each machine's terminal opened a page here, by `machine\nterminal`.
    private var recent: [String: [ContinuousClock.Instant]] = [:]
    private var observation: Task<Void, Never>?

    public init(localhost: RemoteLocalhostService) {
        self.localhost = localhost
    }

    public func start(_ environment: Environment) {
        guard self.environment == nil else { return }
        self.environment = environment
        // task-owner: follows the list of SSH machines for the app's life
        observation = Task { [weak self] in
            for await ids in ObservationStream({ [weak self] in self?.environment?.daemons().map(ObjectIdentifier.init) ?? [] }) {
                self?.follow(ids)
            }
        }
    }

    private func follow(_ ids: [ObjectIdentifier]) {
        let daemons = environment?.daemons() ?? []
        for (id, host) in hosts where !ids.contains(id) {
            host.stop()
            hosts[id] = nil
        }
        for daemon in daemons where hosts[ObjectIdentifier(daemon)] == nil {
            let host = HostURLOpenSubscription(daemon: daemon) { [weak self, weak daemon] id, terminal, url in
                guard let self, let daemon else { return }
                self.answer(id, terminal: terminal, url: url, daemon: daemon)
            }
            hosts[ObjectIdentifier(daemon)] = host
            host.start()
        }
    }

    /// Claims the request, decides and answers. A request another frontend claimed is left alone.
    private func answer(_ id: String, terminal: String, url text: String, daemon: DaemonService) {
        guard let connection = daemon.connection else { return }
        // task-owner: one claim and one result, bounded by the daemon's own five-second deadline
        Task { [weak self] in
            let claim = try? await connection.request(URLOpenClaimRequest(requestID: id))
            guard claim?["claimed"]?.boolValue == true else { return }
            let opened = self?.act(on: text, terminal: terminal, daemon: daemon) ?? false
            _ = try? await connection.request(URLOpenResultRequest(requestID: id, opened: opened))
        }
    }

    /// What the rule says for `text` from `terminal` of `daemon`, done; true only when a page opened.
    private func act(on text: String, terminal: String, daemon: DaemonService) -> Bool {
        guard let environment, let url = URL(string: text),
              let tab = daemon.store.tab(terminalResource: ResourceID(rawValue: terminal)) else { return false }
        let key = daemon.machineID + "\n" + terminal
        let now = ContinuousClock.now
        let opens = (recent[key] ?? []).filter { now - $0 < Self.window }
        recent[key] = opens.isEmpty ? nil : opens
        guard let decision = HostURLOpenDecision.decide(
            url, attendedSecondsAgo: environment.attendedSecondsAgo(tab.id, daemon.machineID), recentOpens: opens.count,
            forward: daemon.supports(DaemonCapability.loopbackForward.rawValue)) else {
            logger.error("host url-open refused: this app's rules library has no host_open op")
            return false
        }
        logger.info("host url-open \(decision.action.rawValue, privacy: .public) (\(decision.reason, privacy: .public))")
        let machine = localhost.machineName(of: daemon)
        switch decision.action {
        case .open:
            guard environment.open(url, daemon.machineID, tab.id) else { return false }
            note(key, at: now)
            return true
        case .hold:
            let message = HostURLOpenStrings.held(site: url.host ?? text, tab: tab.displayTitle, machine: machine)
            environment.hold(message) { [weak self, machineID = daemon.machineID] in
                _ = self?.environment?.open(url, machineID, tab.id)
            }
            return false
        case .refuse:
            if decision.reason == "update" { environment.notice(RemoteLocalhostStrings.helpUpdate(machine)) }
            return false
        }
    }

    private func note(_ key: String, at now: ContinuousClock.Instant) {
        if recent[key] == nil, recent.count >= Self.maxTracked {
            recent = recent.filter { $0.value.contains { now - $0 < Self.window } }
            if recent.count >= Self.maxTracked { recent.removeAll() }
        }
        recent[key, default: []].append(now)
    }
}
