import CmuxNextDaemon

/// A new terminal opened from a tab that shows another machine's terminal
/// (a mixed workspace, plans/cmux-next/data-model.md 1.2b) runs on that
/// machine, like its folder follows the selected tab (cx-2s5t). Only the
/// app knows every session, so the choice of daemon is made here; the
/// terminal itself is created by its own session (`openTerminal`).
extension RemoteTerminalService {
    /// Opens a new terminal on the machine of `tab` in `pane`. False when
    /// `tab` shows no other machine's terminal (the caller opens one on
    /// `home`). A machine that is not connected refuses, never falls back
    /// to `home`: the user asked for a terminal on that machine.
    func openTerminal(besides tab: TabModel?, in pane: PaneModel, home: DaemonService, cwd: String?, typing: String? = nil) -> Bool {
        guard let tab, tab.kind == .remoteTerminal else { return false }
        guard let ref = tab.remote, let machine = services.machines.daemon(session: ref.sessionID) else {
            // The saved reference outlives its SSH session. Consume this
            // request so the caller cannot start a shell on the pane's host.
            services.registry.refuse(WorkspaceVerbStrings.machineNotConnected)
            return true
        }
        guard machine !== home else { return false }
        if let failure = openTerminal(on: machine, in: pane, home: home, cwd: cwd, typing: typing) {
            services.registry.refuse(failure: failure)
        }
        return true
    }
}
