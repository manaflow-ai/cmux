import CmuxCommandPalette

extension CommandPaletteInteractionDismissal {
    /// Whether closing find-window for this interaction puts focus back where it was when
    /// find-window opened.
    var restoresFindWindowFocus: Bool {
        false
    }
}
