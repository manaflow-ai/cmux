/// `app.terminalFirst` in cmux.json: the one switch for working terminal-first (Settings > General > Work Style,
/// the launch's Agent-First or Terminal-First choice, Make cmux Yours). cmux 2.0 feedback: Chief felt forced on and
/// there was no single way back to a plain shell. On:
/// - Chief does not run: no Chief host, no Home or Chief chat opened for the person, no Meet Chief;
/// - every new workspace, window and space a person opens starts with a terminal, never the New Tab page;
/// - Cmd-T opens a terminal and splits keep the terminal (``CmuxConfigSnapshot/newTabOpensTerminal``).
/// Every create path reads ``CmuxConfigSnapshot/terminalFirst``, so a new entry point cannot forget it.
public nonisolated enum TerminalFirstSetting {
    /// UserDefaults: the launch asked Agent-First or Terminal-First on this install (first run or update).
    public static let askedKey = "workStyle.asked"
}

extension CmuxConfigSnapshot {
    /// `app.terminalFirst`; off when unset or not a boolean.
    public var terminalFirst: Bool { root.value(at: TerminalFirstSetting.configPath)?.boolValue ?? TerminalFirstSetting.fallback }

    /// Whether a person's New Tab (Cmd-T) and splits open a terminal instead of the New Tab page: terminal-first, or
    /// the narrower `tabs.newTabTemplate` `terminal` (Cmd-T alone).
    public var newTabOpensTerminal: Bool { terminalFirst || newTabTemplate == .terminal }
}
