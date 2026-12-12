public import CmuxTheme
import Foundation
public import CmuxNextDesignTokens

extension BackdropArt {
    /// The hue Art Color (`appearance.accent: "art"`) takes from this work: the most colorful of its
    /// dominant colors that reads as a hue (not near black or gray), nil when none does (the accent
    /// stays the theme's). `AppTheme` then moves it until every contrast pair of its contract passes.
    /// The rule is `wallpaper.accentHue` in cmux-design-core.
    public var accentHue: ThemeRGB? {
        let palette = metadata.dominantPalette.map { ["r": $0.red, "g": $0.green, "b": $0.blue] }
        guard let best = Metrics.memo.core.value("wallpaper.accentHue", ["palette": palette], as: [String: UInt8]?.self, else: nil),
              let r = best["r"], let g = best["g"], let b = best["b"] else { return nil }
        return ThemeRGB(r: r, g: g, b: b)
    }
}
