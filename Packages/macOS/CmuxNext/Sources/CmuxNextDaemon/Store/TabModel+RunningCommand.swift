extension TabModel {
    /// When the command the person runs in this terminal started, quiet or interactive (`commandSinceMs`, else
    /// `inUseSinceMs`): an idle vim or htop is a running command for whatever keeps or frees a terminal (auto-archive,
    /// hibernation, parking, the dock). Not work in progress: the spinner and keep-awake read `commandSinceMs` only.
    /// An agent TUI typed at the shell (`claude`, `codex`) is `in_use` too, but it is not counted here: its own state
    /// decides (a working agent keeps its workspace, an idle one may hibernate and resume).
    public var runningCommandSinceMs: UInt64? {
        commandSinceMs ?? (agent == nil && agentSession == nil ? inUseSinceMs : nil)
    }

    /// The command that runs is interactive (`in_use`: vim, htop, ssh, a REPL), not an agent: relaunching it loses its
    /// state (an unsaved buffer, a remote session), so freeing never relaunches it.
    public var runsInteractiveCommand: Bool { commandSinceMs == nil && runningCommandSinceMs != nil }
}
