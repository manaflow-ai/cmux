import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon

/// A new terminal opened from a tab that shows another machine's terminal (a mixed workspace, data-model.md 1.2b)
/// runs on that machine in that terminal's folder (remote-spaces-DESIGN.md D3, S13; cx-2s5t). Only the app knows
/// every session, so it picks the daemon; a machine that is not connected refuses, never This Mac instead.
extension RemoteTerminalService {
    /// The connected machine whose terminal `tab` shows, when that is not `home` (the pane's own session).
    func machine(of tab: TabModel?, home: DaemonService) -> DaemonService? {
        source(of: tab, home: home)?.machine
    }

    /// Where a new terminal beside `tab` (in a pane homed on `home`) runs: nil for `home`, else the
    /// remote terminal's connected machine, or (machine nil) the name of a machine that is not connected.
    func source(of tab: TabModel?, home: DaemonService) -> (machine: DaemonService?, name: String)? {
        guard let tab, tab.kind == .remoteTerminal, let ref = tab.remote, ref.sessionID != home.identity?.sessionID else { return nil }
        let machine = services.machines.daemon(session: ref.sessionID)
        if machine === home { return nil }
        let name = machine == nil ? ref.sessionName : machineName(ref)
        return (machine?.connection == nil ? nil : machine, name)
    }

    /// Remote-terminal `tab`'s folder on its machine: what its shell reported (OSC 7), else its session's.
    func folder(of tab: TabModel) -> String? {
        guard let ref = tab.remote else { return nil }
        let reported = services.cache.existingTerminal(tab.id)?.session.model.workingDirectory
        return reported.flatMap(TabModel.path(reported:)) ?? services.machines.daemon(session: ref.sessionID)?.store.tab(terminal: ref.terminalID)?.cwd
    }

    /// The refusal of a new terminal on `daemon` while it is not connected, with the machine's name.
    func notConnected(_ daemon: DaemonService) -> String {
        daemon.isLocal ? MiscHandlerStrings.daemonOffline : RemoteStrings.notConnected(sessionName(of: daemon))
    }

    /// Opens a terminal on `tab`'s machine in `pane` (a split on `edge`, else a tab), in `cwd` else `tab`'s folder,
    /// typing `typing`. False when `tab` shows no other machine's terminal; a machine not connected refuses (true).
    func openTerminal(besides tab: TabModel?, in pane: PaneModel, home: DaemonService, cwd: String?, edge: PaneEdge? = nil,
                      typing: String? = nil, finished: (@MainActor (SurfaceID?) -> Void)? = nil) -> Bool {
        guard let tab, let source = source(of: tab, home: home) else { return false }
        guard let machine = source.machine else {
            services.registry.refuse(RemoteStrings.notConnected(source.name))
            return true
        }
        if let failure = openTerminal(on: machine, in: pane, home: home, cwd: cwd ?? folder(of: tab), splitting: edge.map(Self.direction),
                                      typing: typing, edge: edge, finished: finished) {
            services.registry.refuse(failure: failure)
        }
        return true
    }

    /// Page `key`, opened beside remote-terminal tab `source`, chose a terminal: it opens on that machine and the
    /// page closes once it exists (a refusal keeps it). False for any other choice or source.
    func openFromPage(_ key: String, request: AgentPaneOpenTab, besides source: TabModel?, in pane: PaneController) -> Bool {
        guard request.kind == .terminal, request.cloudTerminal == nil, self.source(of: source, home: pane.daemon) != nil else { return false }
        // Run: one line with its newline (a line break refuses, as on this Mac); `!`: typed as is.
        guard let text = request.run ? NewTabPage.command(request.text) : .some(request.text.isEmpty ? nil : request.text) else { return true }
        return openTerminal(besides: source, in: pane.pane, home: pane.daemon, cwd: nil, typing: text) { [weak pane] surface in
            if surface != nil { pane?.close([StripTabID(key)]) }
        }
    }

    /// The daemon's split side for a pane edge: left and up land as right and down, then move to `edge`.
    static func direction(_ edge: PaneEdge) -> SplitDirection { edge == .left || edge == .right ? .right : .down }
}
