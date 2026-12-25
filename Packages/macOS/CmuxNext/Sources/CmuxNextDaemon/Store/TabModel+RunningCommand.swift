extension TabModel {
    /// When the command the person runs in this terminal started, quiet or interactive (`commandSinceMs`, else
    /// `inUseSinceMs`): an idle vim or htop is a running command for whatever keeps or frees a terminal (auto-archive,
    /// hibernation, parking, the dock). Not work in progress: the spinner and keep-awake read `commandSinceMs` only.
    /// An agent TUI typed at the shell (`claude`, `codex`) is `in_use` too, but it is not counted here: its own state
    /// decides (a working agent keeps its workspace, an idle one may hibernate and resume). An agent whose session
    /// ended (`.done`), or whose newest report is older than the command (``runsLiveAgent``), is not that command, so a
    /// vim started after it counts.
    public var runningCommandSinceMs: UInt64? {
        commandSinceMs ?? (runsLiveAgent ? nil : inUseSinceMs)
    }

    /// An agent runs in this terminal now: a conversation's session, or an agent whose session has not ended and that
    /// is the command that runs (the daemon's `park_eligibility::command_is_agent`). An agent reports only from inside
    /// the command it runs in, so a command that started after its newest report is a later one: an agent that exits
    /// without its end hook leaves its idle row, and a vim started after it is not that agent. Both times are the same
    /// daemon's clock. With no command running, or a report time of 0 (unknown), the row decides. No margin, like the
    /// daemon: a hook the daemon reads before the C mark counts the agent as a command until its next report (its
    /// workspace stays awake), which is the side that never ends a vim.
    public var runsLiveAgent: Bool {
        if agentSession != nil { return true }
        guard let agent, agent.state != .done else { return false }
        guard let since = commandSinceMs ?? inUseSinceMs, agent.updatedAtMs > 0 else { return true }
        return agent.updatedAtMs >= since
    }

    /// Something of the person's runs here, a command or an agent: closing the terminal unasked would lose it.
    public var runsCommandOrAgent: Bool { runsLiveAgent || runningCommandSinceMs != nil }

    /// The command that runs is interactive (`in_use`: vim, htop, ssh, a REPL), not an agent: relaunching it loses its
    /// state (an unsaved buffer, a remote session), so freeing never relaunches it.
    public var runsInteractiveCommand: Bool { commandSinceMs == nil && runningCommandSinceMs != nil }
}

extension WorkspaceModel {
    /// A command or an agent runs in one of its tabs: closing the workspace unasked would lose it.
    public var runsCommandOrAgent: Bool {
        screens.contains { $0.panes.contains { $0.tabs.contains(where: \.runsCommandOrAgent) } }
    }
}
