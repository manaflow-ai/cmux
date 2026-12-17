/// What a person's new tab with nothing beside it opens: a new or empty workspace's first tab (Cmd-N, the sidebar's + and
/// double-click, New Window, Cmd-T in an empty workspace, the empty-workspace repair). The same Rust rule as Cmd-T on a pane
/// (cmux-window-rules `tabs::new_tab_kind`, a person's run that follows the setting), so `tabs.newTabTemplate` `terminal`
/// gives each a terminal; the New Tab page needs a pane that hosts agent tabs.
public enum PersonsFirstTab {
    public static func kind(canHostAgent: Bool, terminalFirst: Bool,
                            rules: WindowRules = WindowRules()) -> WindowRules.NewTabKind {
        rules.newTabKind(WindowRules.NewTabFacts(selectedKind: nil, engine: nil, localBrowser: false, agent: false, newTabPage: false,
                                                 user: true, followsSetting: true, canHostAgent: canHostAgent,
                                                 terminalFirst: terminalFirst))?.kind ?? .terminal
    }
}
