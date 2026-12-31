/// `newTerminal.opensWorkspace` in cmux.json: when enabled, a user-initiated
/// New Terminal control creates a workspace in the current space instead of a
/// tab in the focused workspace. Option-clicking a New Terminal control supplies
/// a one-shot override in either direction. New Tab actions, keyboard shortcuts
/// (such as Ctrl-`), and in-place openers (`remote.openTerminalHere`) always
/// open a tab in the current workspace (``opensWorkspace(setting:toggled:byPerson:byShortcut:allowsWorkspace:)``).
public nonisolated enum NewTerminalWorkspaceSetting {
}

nonisolated extension NewTerminalWorkspaceSetting {
    /// Resolves the persistent preference and the one-shot Option override.
    /// Keeping this rule pure makes the setting behavior easy to verify and
    /// keeps every New Terminal entrypoint on the same decision.
    public static func resolves(setting: Bool, toggled: Bool) -> Bool {
        setting != toggled
    }

    /// Whether a New Terminal run opens a workspace instead of a tab in the
    /// focused workspace: only a person's run (`byPerson`) from a New Terminal
    /// control (`allowsWorkspace`, not `byShortcut`) where
    /// ``resolves(setting:toggled:)`` is true.
    public static func opensWorkspace(setting: Bool, toggled: Bool, byPerson: Bool, byShortcut: Bool = false,
                                      allowsWorkspace: Bool = true) -> Bool {
        byPerson && allowsWorkspace && !byShortcut && resolves(setting: setting, toggled: toggled)
    }
}
