import Foundation

/// Where the chrome's accent comes from (`appearance.accent`; the web module's `AppAccent`).
///
/// ``neutral`` (the default) is the foreground without hue. ``theme`` is the palette's
/// signature hue: magenta, else blue, else cyan, else neutral when the palette has no color.
/// A color name is that hue in the theme's colors: its ANSI slot (the brighter of its normal and
/// bright variants) when that reads as the hue, else the theme's color nearest it, else Ghostty's
/// default for the name (`AppTheme.namedAccent`); never a slot a theme gave another hue.
public enum ThemeAccent: String, CaseIterable, Hashable, Sendable {
    case neutral, theme, red, green, yellow, blue, magenta, cyan

    /// The ANSI slot of a named accent (its bright variant is 8 higher); nil for neutral and theme.
    var slot: Int? {
        switch self {
        case .neutral, .theme: nil
        case .red: 1
        case .green: 2
        case .yellow: 3
        case .blue: 4
        case .magenta: 5
        case .cyan: 6
        }
    }

    /// The OKLCH hue (degrees) of a named accent: that sRGB primary or secondary's; nil for neutral
    /// and theme. Same as `ACCENT_HUES` in appTheme.ts.
    var hue: Double? {
        switch self {
        case .neutral, .theme: nil
        case .red: 29
        case .green: 142
        case .yellow: 110
        case .blue: 264
        case .magenta: 328
        case .cyan: 195
        }
    }
}
