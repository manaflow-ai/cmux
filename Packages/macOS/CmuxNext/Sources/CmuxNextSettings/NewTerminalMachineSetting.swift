/// `newTerminal.opensOnChatMachine` in cmux.json (on by default): in a workspace whose chat runs on a Cloud
/// machine, New Terminal Tab opens a shell on that machine, in the agent's folder; New Terminal Tab on This Mac
/// opens one here. The decision is Rust's (cmux-window-rules `new_terminal`). Leo, 2026-12-01: "a new terminal
/// would be inside that VM".
public nonisolated enum NewTerminalMachineSetting {
}

nonisolated extension NewTerminalMachineSetting {
    /// The setting in `root` (a snapshot's cmux.json), on when unset or not a Boolean.
    public static func opensOnChatMachine(_ root: JSONValue?) -> Bool {
        root?.value(at: configPath)?.boolValue ?? fallback
    }
}
