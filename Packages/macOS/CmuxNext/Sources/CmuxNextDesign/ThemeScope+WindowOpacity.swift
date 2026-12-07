public extension ThemeScope {
    /// The window's opacity over a picture (`appearance.backgroundOpacity`, set on the app's scope
    /// with ``setBackdropWindowOpacity(_:)`` and inherited by its descendants, as the tint is): how
    /// much of the desktop the window hides, apart from how strongly the picture shows
    /// (``backdropTintOpacity``, `appearance.pictureOpacity`). nil keeps the picture covering the desktop.
    var backdropWindowOpacity: Double? { windowOpacity ?? parent?.backdropWindowOpacity }

    /// Sets the window's opacity over a picture, 0...1, for this scope and every descendant without
    /// one of its own, and repaints the backgrounds that show it; nil keeps the picture covering
    /// what is behind the window. A non-finite value is nil.
    func setBackdropWindowOpacity(_ opacity: Double?) {
        ThemeRepaint.batch {
            let opacity = opacity.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
            guard windowOpacity != opacity else { return }
            windowOpacity = opacity
            repaintBackdropArt()
        }
    }
}
