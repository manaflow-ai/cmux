public import CmuxNextDaemon

extension WorkspaceSpawn {
    /// Decide the first tab before the sidebar row, key hold and daemon create choose their paths.
    /// Explicit pages, sessions and browsers build their own spawn. A command always needs a terminal.
    public init(byPerson: Bool, terminals: Bool, cwd: String? = nil, profile: ProfileID? = nil,
                name: String? = nil, command: String? = nil) {
        self.init(cwd: cwd, name: name, command: command, keep: command != nil, profile: profile)
        settle(newTabPage: byPerson && !terminals && command == nil, byPerson: byPerson, terminals: terminals)
    }

    /// Settings > General > Work style: with Terminals (`terminals`), a person's Cmd-N opens a terminal, not the New Tab
    /// page. Re-pin bridge: the pinned app FFI predates `NewWorkspaceFacts.terminal_first`, so the spawn asks for no page
    /// here too, which every version of the rule reads the same way. Delete the bridge once the FFI re-pin lands.
    public mutating func workStyle(terminals: Bool) -> Bool {
        if terminals { opensNewTabPage = false }
        return terminals
    }

    /// Takes Rust's answer (`NewWorkspaceDecision`): only the person's own run opens the New Tab page and its key hold;
    /// with Terminals, the person's own run with no command is ``personsTerminalWorkspace``.
    public mutating func settle(newTabPage: Bool, byPerson: Bool, terminals: Bool) {
        opensNewTabPage = newTabPage
        personsTerminalWorkspace = terminals && byPerson && command == nil
    }
}
