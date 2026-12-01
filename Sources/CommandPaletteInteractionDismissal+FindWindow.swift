import CmuxCommandPalette

extension CommandPaletteInteractionDismissal {
    /// Whether closing find-window for this interaction puts focus back where it was when
    /// find-window opened.
    ///
    /// Menu tracking keeps the window key, so focus goes back before the menu's own loop
    /// runs, as it does for the palette; a command picked from the menu can still move it.
    /// A click puts focus where it lands, inside the window or in another one.
    /// - Parameter windowIsKey: Whether find-window's own window is key. Every window
    ///   sees the menu bar begin tracking, and only the key window's find-window gives
    ///   focus back.
    func restoresFindWindowFocus(windowIsKey: Bool) -> Bool {
        self == .mainMenuBeganTracking && windowIsKey
    }
}
