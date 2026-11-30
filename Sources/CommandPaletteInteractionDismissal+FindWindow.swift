import CmuxCommandPalette

extension CommandPaletteInteractionDismissal {
    /// Whether closing find-window for this interaction puts focus back where it was when
    /// find-window opened.
    ///
    /// Menu tracking keeps the window key, so focus goes back before the menu's own loop
    /// runs, as it does for the palette; a command picked from the menu can still move it.
    /// A click puts focus where it lands, inside the window or in another one.
    var restoresFindWindowFocus: Bool {
        self == .mainMenuBeganTracking
    }
}
