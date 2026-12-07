public extension ThemeScope {
    /// The window's opacity over a picture (`appearance.backgroundOpacity`, set on the app's scope
    /// with ``setBackdropWindowOpacity(_:)``; every scope of the tree shares it): how much of the
    /// desktop the window hides, apart from how strongly the picture shows (``backdropTintOpacity``,
    /// `appearance.pictureOpacity`). nil keeps the picture covering the desktop.
    var backdropWindowOpacity: Double? { store.backdropWindowOpacity }

    /// Sets the window's opacity over a picture, 0...1, and repaints the backgrounds that show it;
    /// nil keeps the picture covering what is behind the window. A non-finite value is nil.
    func setBackdropWindowOpacity(_ opacity: Double?) {
        ThemeRepaint.batch {
            let opacity = opacity.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
            guard store.backdropWindowOpacity != opacity else { return }
            store.backdropWindowOpacity = opacity
            (store.root ?? self).repaintBackdropArt()
        }
    }
}
