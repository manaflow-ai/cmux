public import Foundation
public import CmuxNextDesignTokens

/// The CSS value writers ``WebTheme`` fills its payload with (split from WebTheme.swift).
nonisolated extension WebTheme {
    /// The glass secondary ink's share of the text as a color-mix percentage (``GlassMenuMaterial/webSecondaryInk(for:)``).
    static func glassInkSecondary(_ tokens: ThemeTokens) -> String {
        "\(Int((GlassMenuMaterial.webSecondaryInk(for: tokens) * 100).rounded()))%"
    }

    /// `--cmux-menu-clear` for `tokens` (``GlassMenuMaterial/webClear(for:)``), to 3 decimals: 1 where the theme keeps
    /// the 40% veil, 1/6 at the 90% cap.
    static func menuClear(_ tokens: ThemeTokens) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), GlassMenuMaterial.webClear(for: tokens))
    }

    /// `rgba(r, g, b, a)` with 0-255 channels.
    public static func css(_ color: ThemeRGB) -> String {
        func channel(_ value: Double) -> Int { Int((value * 255).rounded()) }
        return "rgba(\(channel(color.red)), \(channel(color.green)), \(channel(color.blue)), \(cssAlpha(color.alpha)))"
    }

    /// `alpha` as the 8-bit alpha the native layer draws (round(alpha x 255) / 255), written to 3 decimals, which
    /// every engine reads back as that same 8-bit value. Before, an alpha on a half step (0.1 x 255 = 25.5, the
    /// light theme's pressed row) drew 26/255 natively and 25/255 in WebKit, a level apart over the whole row
    /// (Liquid Glass Parity, fleet step e573c84a).
    static func cssAlpha(_ alpha: Double) -> Double {
        ((alpha * 255).rounded() / 255 * 1000).rounded() / 1000
    }

    /// `color` as pages read it from `css`: each channel and the alpha rounded to 8 bits.
    public static func cssRounded(_ color: ThemeRGB) -> ThemeRGB {
        func channel(_ value: Double) -> Double { (value * 255).rounded() / 255 }
        return ThemeRGB(red: channel(color.red), green: channel(color.green), blue: channel(color.blue),
                        alpha: cssAlpha(color.alpha))
    }
}
