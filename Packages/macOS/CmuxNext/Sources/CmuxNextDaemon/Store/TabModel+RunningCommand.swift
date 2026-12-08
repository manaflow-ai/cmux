extension TabModel {
    /// When the command the person runs in this terminal started, quiet or interactive (`commandSinceMs`, else
    /// `inUseSinceMs`): an idle vim or htop is a running command for whatever keeps or frees a terminal (auto-archive,
    /// hibernation, parking, the dock). Not work in progress: the spinner and keep-awake read `commandSinceMs` only.
    public var runningCommandSinceMs: UInt64? { commandSinceMs ?? inUseSinceMs }
}
