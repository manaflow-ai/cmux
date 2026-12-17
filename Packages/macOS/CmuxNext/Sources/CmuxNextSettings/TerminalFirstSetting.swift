/// Terminal-First: Settings > General > Work Style set to Terminals (`tabs.newTabTemplate` `terminal`), the one switch
/// for working terminal-first. cmux 2.0 feedback: Chief felt forced on and there was no single way back to a plain
/// shell. With Terminals:
/// - Chief does not run: no Chief host, no Home or Chief chat opened for the person, no Meet Chief;
/// - every new workspace, window and space a person opens starts with a terminal, never the New Tab page;
/// - Cmd-T opens a terminal and splits keep the terminal.
/// Every create path reads ``isOn(_:)``, so a new entry point cannot forget it. The launch asks
/// Agents First or Terminal First once (`WorkStyleAsk`), and Make cmux Yours writes the same value.
public nonisolated struct TerminalFirstSetting {
    public nonisolated init() {}
    /// UserDefaults: the launch asked Agents First or Terminal First on this install (first run or update).
    public static let askedKey = "workStyle.asked"

    /// Work Style is Terminals (`tabs.newTabTemplate` `terminal`) in `snapshot`; off with no settings yet.
    public static func isOn(_ snapshot: CmuxConfigSnapshot?) -> Bool { snapshot?.newTabTemplate == .terminal }
}
