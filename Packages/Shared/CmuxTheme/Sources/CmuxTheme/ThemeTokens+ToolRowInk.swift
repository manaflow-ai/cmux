import Foundation

extension ThemeTokens {
    /// The least share of `textPrimary` at which a tool row's ink (the agent pane's
    /// `--cv-activity-text`: the text color at a share, over the window) still reads at text contrast
    /// (4.5:1) on the opaque window. The pane draws that ink at its instrument level (58%) or this
    /// floor, whichever is higher, so a theme whose foreground sits close to its paper (Sakura's
    /// plum, Frutiger Aero 2027's navy on their tinted light paper read 3.72 and 3.78:1 at 58%) darkens
    /// just to the floor, and every other theme keeps its 58%. 1 when even the full text color falls
    /// short. Mirrored by `toolRowInkFloor` in webviews/src/gallery/theme/tokens.ts.
    ///
    /// It aims a little over the line (`toolRowInkContrast`, 4.6:1): the page mixes the ink in 8-bit
    /// channels and antialiases the glyphs, so a share fitted to exactly 4.5:1 painted at 4.49:1 on Rose
    /// Pine Dawn (control-contrast cv-worked__toggle).
    public static let toolRowInkContrast = 4.6

    public var toolRowInkFloor: Double {
        let surface = windowBackground.withAlpha(1)
        let primary = textPrimary.composited(over: surface)
        let minimum = Self.toolRowInkContrast
        if primary.contrast(with: surface) < minimum { return 1 }
        var low = 0.0, high = 1.0
        for _ in 0..<12 {
            let mid = (low + high) / 2
            if surface.mixed(toward: primary, mid).contrast(with: surface) >= minimum { high = mid } else { low = mid }
        }
        return high
    }
}
