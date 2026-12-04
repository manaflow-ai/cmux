import AppKit
import CmuxNextDesign

extension PageWebView {
    /// The page theme from this view's scope and ``themeSurface``: the surface's override (from
    /// `backgrounds`, the app's) replaces the page background; nil keeps the scope's own.
    /// Built in this view's scope (`performWithTheme`): whether the window is see-through here
    /// comes from that scope's picture and tint, not the app's. Built outside it, a workspace's
    /// picture over an opaque theme painted the page solid, a black chat over the wallpaper (#28867).
    func currentTheme(backgrounds: SurfaceBackgrounds = ThemeScope.app.surfaceBackgrounds) -> WebTheme {
        performWithTheme {
            // The app's Reduce Transparency state (the system setting unless Debug or a test pins it),
            // as the window, pane and terminal backdrops read it.
            WebTheme(themeTokens, reduceTransparency: ReduceTransparency.shared.isEnabled,
                     surface: themeSurface ?? .internalPage, backgrounds: backgrounds)
        }
    }
}
