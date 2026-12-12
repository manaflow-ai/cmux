/// `app.warnBeforeQuitShortcut` (https://github.com/manaflow-ai/cmux/issues/48621): the first
/// Cmd-Q warns, and holding it or pressing it again quits. On when unset or invalid.
nonisolated extension CmuxConfigSnapshot {
    /// `app.warnBeforeQuitShortcut`.
    public var warnBeforeQuitShortcut: Bool {
        root.value(at: Self.warnBeforeQuitShortcutPath)?.boolValue ?? Self.warnBeforeQuitShortcutDefault
    }
}
