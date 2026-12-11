public import CmuxNextDesignTokens

public extension ThemeScope {
    /// What the picture this scope shows asks of a light theme's veil (``PictureLegibility``), once it decoded; nil
    /// with no picture or before it decoded. Pass it to ``WindowBackdrop`` as `legibility`.
    var backdropLegibility: PictureLegibility? {
        _ = store.backdropRevision.value // Observed: re-read when a picture's legibility arrives.
        guard let selection = backdropSelection ?? backdropArt.map(BackdropSelection.art) else { return nil }
        return store.pictureLegibility(for: selection.resolved(dark: tokens.isDark).id)
    }
}
