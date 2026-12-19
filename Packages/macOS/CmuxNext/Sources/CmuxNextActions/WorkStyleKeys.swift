/// Ctrl-` opens the kind of tab the work style does not (Settings > General > Work style): with Terminals (Cmd-T and
/// Cmd-N open a terminal) it is the New Tab page's key, and New Terminal Tab has none. A person's own key for either
/// action wins over this (`ActionRegistry.effectiveShortcut`).
public nonisolated struct WorkStyleKeys {
    public nonisolated init() {}
    /// The default keys that change while ``ActionRegistry/terminalsWorkStyle`` is on; nil removes the key.
    public static let terminals: [ActionID: Shortcut?] = [
        "newSurface": nil,
        "newTab.page": Shortcut("`", modifiers: [.control]),
    ]
}
