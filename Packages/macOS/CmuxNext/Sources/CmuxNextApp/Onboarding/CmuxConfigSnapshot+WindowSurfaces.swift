import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextSettings

extension CmuxConfigSnapshot {
    /// The surface backgrounds the window's scope paints from (`TerminalThemeSetting`): the file's
    /// `appearance.surfaces` and `appearance.twoTone`, plus the window style's chrome tone
    /// (`ChromeStyle.stripTone`, Classic), which a surface's own color or the two-tone still beats.
    var windowSurfaceBackgrounds: SurfaceBackgrounds {
        var backgrounds = surfaceBackgrounds
        backgrounds.stripTone = chromeStyle.stripTone
        return backgrounds
    }
}
