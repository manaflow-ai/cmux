import CmuxNextCompat
package import CmuxNextDaemon
import CmuxNextDaemonService
package import Foundation
import Observation

/// The port marks of terminal tabs: the port a terminal's program listens on, read from that terminal's own machine
/// (`terminal-ports`, `terminal-ports-v1`). Nothing polls: each machine's daemon rewrites its workspace's `ports`
/// status entry when a terminal's output names a port that accepts, or when a port it knew stops accepting (it
/// checks again at the terminal's next output). A change of that entry asks the daemon again for the terminals of
/// that workspace only (``ObservedItemsFeed``: one observation per workspace), each of its live terminals once. A
/// remote-terminal tab shows the mark its terminal has on its own machine (the session's daemon, by terminal id); a
/// terminal that no tab of its machine shows has no surface to ask there and shows none. A daemon without the
/// capability shows no mark.
@MainActor
@Observable
package final class TerminalPortMarks {
    /// One terminal's mark: its newest listening port, and the address its program printed.
    package nonisolated struct Mark: Equatable, Sendable {
        package var port: UInt16
        package var url: URL
        package var help: String
    }

    static let capability = "terminal-ports-v1"
    /// The status entry each daemon keeps for its workspace's accepting ports (`ports`, ":3000, :5173").
    static let portsKey = "ports"
    /// One workspace's `ports` entry as the watch sees it.
    nonisolated struct Ports: Equatable, Sendable {
        var workspace: String
        var text: String
    }

    /// Marks by tab id of the daemon that holds the terminal, and by `<session id>/<terminal id>` for remote-terminal tabs.
    private(set) var marks: [String: Mark] = [:]
    @ObservationIgnored private let machines: any RemoteLocalhostMachines
    /// One observation per workspace of a machine that serves `terminal-ports`: a change of one workspace's entry
    /// re-reads that workspace only.
    @ObservationIgnored private var feed: ObservedItemsFeed<WorkspaceModel, Ports>?
    /// The `ports` text each workspace last showed, by workspace id.
    @ObservationIgnored private var seen: [String: String] = [:]
    /// The ask running for each workspace; a newer change cancels it.
    @ObservationIgnored private var asks: [String: Task<Void, Never>] = [:]

    package init(machines: any RemoteLocalhostMachines) {
        self.machines = machines
    }

    /// Tab `tab`'s mark (a terminal, or a remote terminal of another session), nil when its program listens on nothing
    /// its machine's daemon found. The first read starts the watch.
    package func mark(for tab: TabModel) -> Mark? {
        if feed == nil { start() }
        switch tab.kind {
        case .pty: return marks[tab.id]
        case .remoteTerminal: return tab.remote.flatMap { marks[Self.terminalKey(session: $0.sessionID, terminal: $0.terminalID.rawValue)] }
        default: return nil
        }
    }

    static func terminalKey(session: String, terminal: String) -> String { "\(session.lowercased())/\(terminal)" }

    /// The keys of terminal tab `tab` of `daemon`'s tree: its tab id, and its terminal's for remote-terminal tabs.
    private static func keys(_ tab: TabModel, of daemon: DaemonService) -> [String] {
        guard let session = daemon.identity?.sessionID, let terminal = tab.terminalID?.rawValue else { return [tab.id] }
        return [tab.id, terminalKey(session: session, terminal: terminal)]
    }

    private func start() {
        let feed = ObservedItemsFeed<WorkspaceModel, Ports>(
            list: { [weak self] in
                self.map { owner in owner.machines.daemons.filter { $0.supports(Self.capability) }.flatMap(\.store.workspaces) }
            },
            id: { "\(ObjectIdentifier($0))" },
            item: { Ports(workspace: $0.id, text: $0.status?.entries.first { $0.key == Self.portsKey }?.text ?? "") },
            update: { [weak self] update in
                switch update {
                case .items(let all):
                    self?.changed(all)
                case .item(let change):
                    self?.changed([change.new])
                }
            })
        self.feed = feed
        feed.start()
    }

    private func changed(_ items: [Ports]) {
        for item in items where seen[item.workspace] != item.text {
            seen[item.workspace] = item.text
            asks.removeValue(forKey: item.workspace)?.cancel()
            guard let daemon = machines.daemons.first(where: { $0.store.workspace(id: item.workspace) != nil }),
                  let workspace = daemon.store.workspace(id: item.workspace) else { continue }
            let terminals = workspace.allTabs.filter(\.isLiveTerminal)
            guard !item.text.isEmpty else {
                for key in terminals.flatMap({ Self.keys($0, of: daemon) }) where marks[key] != nil { marks[key] = nil }
                continue
            }
            asks[item.workspace] = ask(daemon, terminals: terminals)
        }
    }

    private func ask(_ daemon: DaemonService, terminals: [TabModel]) -> Task<Void, Never> {
        let surfaces = terminals.map { (keys: Self.keys($0, of: daemon), surface: $0.surface) }
        // task-owner: one round of `terminal-ports` for one workspace's terminals; a newer change cancels it.
        return Task { [weak self, weak daemon] in
            for terminal in surfaces {
                guard let daemon, !Task.isCancelled else { return }
                let answer = await daemon.request("terminal-ports") { connection in
                    try await connection.request(TerminalPortsRequest(surface: terminal.surface))
                }
                guard !Task.isCancelled, let self else { return }
                let mark = answer?.listeners.first.map(Self.mark(of:))
                for key in terminal.keys where marks[key] != mark { marks[key] = mark }
            }
        }
    }

    private static func mark(of listener: TerminalPortsRequest.Listener) -> Mark {
        let url = URL(string: listener.url).flatMap { ["http", "https"].contains($0.scheme ?? "") ? $0 : nil }
            ?? URL(string: "http://localhost:\(listener.port)/")
            ?? URL(fileURLWithPath: "/")
        return Mark(port: listener.port, url: url, help: LinkMachineStrings.portHelp(url.absoluteString))
    }
}
