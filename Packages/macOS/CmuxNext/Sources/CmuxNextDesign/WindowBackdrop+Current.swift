public import CmuxNextDesignTokens

public extension WindowBackdrop {
    /// The backdrop a pane or page decides its own painting from: `tokens` with the active
    /// scope's art selection (the app's outside a scope), so over art the panes stay clear glass
    /// and the art reads through the window's one tint.
    @MainActor static func current(_ tokens: ThemeTokens, reduceTransparency: Bool = false) -> WindowBackdrop {
        let scope = ThemeContext.activeScope ?? ThemeScope.app
        return WindowBackdrop(tokens, reduceTransparency: reduceTransparency, selection: ThemeContext.activeBackdropSelection,
                              tintOpacity: scope.backdropTintOpacity, windowOpacity: scope.backdropWindowOpacity)
    }

    /// The tint the active scope's window shows under its surfaces (``tintOpacity``, the picture's
    /// tint over art), which a surface's own opacity is measured against
    /// (``SurfaceBackgrounds/fill(for:tokens:windowTint:)``).
    @MainActor static func currentTint(_ tokens: ThemeTokens) -> Double {
        current(tokens).tintOpacity
    }
}

public extension ThemeScope {
    /// The window opacity this scope's window paints, where Settings' unset Window Opacity slider
    /// rests: the theme's opacity, or over a background picture how much of the desktop the
    /// picture and its tint hide together (1 while the picture covers it).
    var shownWindowOpacity: Double {
        guard let backdrop = shownPictureBackdrop else { return Self.wholePercent(input.backgroundOpacity) }
        return Self.wholePercent(backdrop.isOpaque ? input.backgroundOpacity : backdrop.windowOpacity)
    }

    /// How strongly this scope's picture shows over the theme color, where Settings' unset Picture
    /// Opacity slider rests; nil without a picture.
    var shownPictureOpacity: Double? { shownPictureBackdrop?.pictureOpacity.map(Self.wholePercent) }

    /// Settings shows both as percents: a theme's derived tint (0.59996) read "40.004 %".
    private static func wholePercent(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    /// The backdrop this scope's window draws while it shows a picture; nil without one.
    private var shownPictureBackdrop: WindowBackdrop? {
        _ = store.backdropRevision.value // Observed: re-read when the picture changes.
        guard backdropSelection != nil else { return nil }
        return WindowBackdrop(tokens, art: backdropArt, selection: backdropSelection, tuning: appearanceTuning,
                              tintOpacity: backdropTintOpacity, windowOpacity: backdropWindowOpacity)
    }
}
