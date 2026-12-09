/// Actions a person finds only in the command palette (Shift-Cmd-P), by their own key and by the CLI: no
/// right-click or + menu row (``ContextMenuCatalog`` drops their placements), no visible menu bar row
/// (`MainMenu.compactMainMenuItems` keeps a hidden item that holds the key in every window) and no New Tab page row
/// (`AgentPaneOmnibar.Action.pageMayRun`), whatever placements the catalog gives them. The action itself and
/// everything it opens stay as they are.
///
/// Lawrence 2026-12-07: "hide screen sharing from new tab page like context menu and plus button whatever, like make
/// it so it is only discoverable through cmd shift p", then "dont remove screenshare stuff". Screen Sharing
/// (`macScreen.open`) had six such rows: the New Tab menu's (Abdulaziz Albahar, 8643268943db, 2026-10-29), the pane and
/// tab menus' (Leo, #42789, 2026-11-13), File's (Leo, #44157, 2026-11-15), its machine list under the + chevron (Leo,
/// #48791, 2026-11-21; it hangs on the New Tab menu's row, and `MacScreenPickerMenu` stays for when a row returns) and
/// the New Tab page's bar, which lists palette rows.
nonisolated extension ActionID {
    /// The palette-only actions.
    public static let paletteOnly: Set<ActionID> = ["macScreen.open"]

    /// Whether this action (or the action a legacy alias of it names) is offered only in the palette.
    public var isPaletteOnly: Bool {
        Self.paletteOnly.contains(self) || ActionCatalog.legacyAliases[self].map(Self.paletteOnly.contains) == true
    }
}
