import Foundation

/// What `endSessionsAndStop` did.
public struct EndedSessions: Sendable, Equatable {
    public var endedTerminals: UInt64
    /// The placed terminals kept their tabs (`end-terminals-keep-layout-v1`).
    public var keptLayout: Bool
    /// Every step that failed, in order. Empty when everything ended.
    public var failures: [EndSessionsFailure]
    /// `shutdown-daemon end_terminals` answered: every terminal ended and the daemon stopped, whatever else
    /// failed before it (a workspace that did not close). Nothing is left for a second ask, and nobody answers one.
    public var daemonStopped: Bool { !failures.contains { $0.step == .shutdownDaemon } }

    public init(endedTerminals: UInt64, keptLayout: Bool, failures: [EndSessionsFailure] = []) {
        self.endedTerminals = endedTerminals
        self.keptLayout = keptLayout
        self.failures = failures
    }
}

/// One step of `endSessionsAndStop` that failed, with the daemon's error.
public struct EndSessionsFailure: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        /// Listing the workspaces to close (End Everything).
        case listWorkspaces
        /// Closing one workspace (End Everything), by its name.
        case closeWorkspace(name: String)
        /// `shutdown-daemon end_terminals`: the terminals did not end.
        case shutdownDaemon
        /// The daemon cannot end sessions (no `terminal-reap-v1`).
        case unsupported
        /// The local acpmux daemon did not end its agents (`_acpmux/shutdown
        /// endAgents`), or did not exit in time.
        case endAgents
    }

    public var step: Step
    /// The daemon's steps: the step's own error, for the log. It can name a
    /// socket path or a program, so the quit's dialog says the step in plain
    /// words instead. The agents' step: the app's own sentence for the dialog,
    /// empty when the end failed with an error of its own.
    public var message: String
    /// Whether the failed step may have left terminals or agents running. A
    /// workspace that was not read or did not close runs nothing once the
    /// terminals ended.
    public var mayLeaveRunning: Bool {
        switch step {
        case .listWorkspaces, .closeWorkspace: false
        case .shutdownDaemon, .unsupported, .endAgents: true
        }
    }

    public init(step: Step, message: String) {
        self.step = step
        self.message = message
    }
}

/// Quit's end choices on one daemon (`DaemonConnection.endSessionsAndStop`):
/// stops the connection (so the daemon's exit cannot trigger a reconnect
/// that starts a new daemon), then ends every terminal and stops the daemon
/// (`shutdown-daemon end_terminals`). With `deletingWorkspaces` (End
/// Everything) it first closes every workspace except the store's home
/// workspace, which every close path refuses (`home_not_closable`) and which
/// stays, so the next owner starts with Home only. With `keepingLayout` (End
/// Sessions, Keep Layout) on a daemon that serves
/// `end-terminals-keep-layout-v1` and `tab-restart-kept-layout-v1`, placed
/// terminals keep their tabs, dead, so a shell starts in each in place: on
/// its workspace's first show, or at the next launch for a terminal that ran
/// an agent (`relaunchKeptTabs`); other daemons remove the tabs. Both run on their own
/// socket.
///
/// No step stops the others: a workspace that does not close is recorded
/// and the shutdown still runs. Every failed step is returned in `failures`,
/// so the quit flow can show them and offer Retry; a retry on the same
/// connection runs every step again, so the caller asks again only while
/// the daemon has not stopped (`EndedSessions.daemonStopped`).
enum SessionEnding {
    static func run(on connection: DaemonConnection, deletingWorkspaces: Bool, keepingLayout: Bool) async -> EndedSessions {
        let identity = await connection.identity
        // Kept tabs restart only in place (`restart-tab` of a kept tab), so a
        // daemon that cannot do that removes the tabs instead of keeping them.
        let keepsLayout = keepingLayout && !deletingWorkspaces
            && identity?.supports(DaemonCapability.endTerminalsKeepLayout.rawValue) == true
            && identity?.supports(DaemonCapability.tabRestartKeptLayout.rawValue) == true
        await connection.close()
        var failures: [EndSessionsFailure] = []
        if deletingWorkspaces { failures = await closeEveryWorkspace(endpoint: await connection.endpoint) }
        do {
            let reply = try await connection.shutdownDaemon(endTerminals: true, keepLayout: keepsLayout)
            return EndedSessions(endedTerminals: reply.endedTerminals ?? 0, keptLayout: keepsLayout, failures: failures)
        } catch {
            failures.append(EndSessionsFailure(step: .shutdownDaemon, message: String(describing: error)))
            return EndedSessions(endedTerminals: 0, keptLayout: false, failures: failures)
        }
    }

    /// Closes every workspace but Home on a short-lived socket (their
    /// terminals detach; `shutdown-daemon end_terminals` then ends them).
    /// Returns one failure per workspace that did not close, or one for the
    /// listing; it never stops at the first.
    static func closeEveryWorkspace(endpoint: DaemonEndpoint?) async -> [EndSessionsFailure] {
        guard let endpoint else { return [EndSessionsFailure(step: .listWorkspaces, message: String(describing: DaemonError.notConnected))] }
        let transport: LineTransport
        do {
            transport = try LineTransport(path: endpoint.socketPath, bridge: endpoint.bridge)
        } catch {
            return [EndSessionsFailure(step: .listWorkspaces, message: String(describing: error))]
        }
        transport.start(onEvent: { _, _, _ in }, onClose: { _ in })
        defer { transport.close() }
        let tree: DaemonTree
        do {
            tree = try await DaemonConnection.perform(ListWorkspacesRequest(), on: transport)
        } catch {
            return [EndSessionsFailure(step: .listWorkspaces, message: String(describing: error))]
        }
        var failures: [EndSessionsFailure] = []
        for workspace in tree.workspaces where !workspace.isHome {
            let ref: WorkspaceRef = workspace.key.map { .key($0) } ?? .handle(workspace.id)
            do {
                _ = try await DaemonConnection.perform(CloseWorkspaceRequest(workspace: ref, mutation: nil), on: transport)
            } catch {
                failures.append(EndSessionsFailure(step: .closeWorkspace(name: workspace.name), message: String(describing: error)))
            }
        }
        return failures
    }
}
