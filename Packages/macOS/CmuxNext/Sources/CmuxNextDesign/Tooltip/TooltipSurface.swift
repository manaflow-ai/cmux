public import CmuxTheme
public import Foundation
public import CmuxNextDesignTokens

/// The one tooltip surface, native and pages (Leo, 2026-10-14): frosted
/// glass, a strong blur under a tint dense enough that the text reads over
/// anything, a one-device-pixel rim in the separator color and a small tight
/// shadow. Reduce Transparency draws the opaque popup surface instead.
///
/// The tint is the popup surface (`opaqueOverlayFill`) at `tintAlpha`: the
/// least alpha, from `minimumTintAlpha` up to `maximumTintAlpha`, at which the
/// ink keeps 4.5:1 over the tint laid on pure black and on pure white. The
/// blur only averages what is under it, so those two are the worst a backdrop
/// can do. A low-contrast theme (Solarized dark) reaches no such alpha: its
/// tint is first walked away from the ink, then its ink toward the ink's own
/// extreme, until one does, so the tooltip is glass in every theme, never the
/// solid popup surface (Codex review of #23970). Pages get the tint as
/// `--cmux-tooltip-tint` and the ink as `--cmux-tooltip-ink` (`WebTheme`) and
/// the rest from pages/shared/desktop.css (`--tooltip-*`); a web test reads
/// these constants and fails when the two drift.
public nonisolated struct TooltipSurface: Hashable, Sendable {
    /// The blur under the tint, in points (pages: `--tooltip-blur`). The
    /// native panel's `NSVisualEffectView` blurs by its material; this is
    /// the pages' radius, matched to it by eye.
    public static let blurRadius: Double = 24
    /// The least tint alpha (pages' fallback without the host's tint:
    /// `--tooltip-tint`): dense enough that the glass reads as a surface,
    /// light enough that the backdrop's color shows. The 4.5:1 rule decides
    /// above it (about 0.7 dark, 0.6 light; Leo 2026-10-18: tooltips were too opaque at 0.86).
    public static let minimumTintAlpha: Double = 0.6
    /// The most tint alpha: above it the tooltip reads as a solid card, not glass (Leo: glass,
    /// never opaque). A theme that needs more moves its tint and ink instead (`init(fill:ink:)`).
    public static let maximumTintAlpha: Double = 0.9
    /// The shadow: elevation 1, small and tight (`--elevation-1` in pages).
    @MainActor public static var shadow: Elevation { PopupStyle.elevation1 }

    /// The opaque popup surface: the whole surface under Reduce Transparency.
    public var fill: ThemeRGB
    /// The text color the surface carries: the theme's, unless it misses 4.5:1 over `fill` (the
    /// Reduce Transparency surface) or no tint up to `maximumTintAlpha` reads under it; then walked
    /// toward its extreme until both hold.
    public var ink: ThemeRGB
    /// The glass's tint: translucent, at most `maximumTintAlpha`, and `ink` keeps 4.5:1 over it
    /// laid on any backdrop.
    public var tint: ThemeRGB

    /// The surface for `fill` and `ink`: Rust walks the ink and the tint until both read (`hover.tooltipSurface`).
    /// The ink must keep 4.5:1 over `fill` itself, the opaque surface Reduce Transparency draws under the same ink
    /// (Codex review of #23970: #839496 over #0A333E read 4.27:1 there), so an ink that misses is first walked toward
    /// its own extreme (white or black), in 1% steps, until it reads. The tint is then `fill` at the least alpha from
    /// `minimumTintAlpha` to `maximumTintAlpha` at which the ink keeps 4.5:1 over it laid on black and on white, as
    /// drawn and as rounded for pages; else its color is walked away from the ink until it has one; at that extreme,
    /// the ink is walked further toward its own. A fill no walked ink reads on (mid grey under white) takes the
    /// extreme ink that reads best on it over the opposite extreme's tint, so the result is always translucent.
    public init(fill: ThemeRGB, ink: ThemeRGB) {
        struct Color: Codable {
            let red, green, blue, alpha: Double
            init(_ c: ThemeRGB) { red = c.red; green = c.green; blue = c.blue; alpha = c.alpha }
            var rgb: ThemeRGB { ThemeRGB(red: red, green: green, blue: blue, alpha: alpha) }
        }
        struct Request: Encodable { let fill, ink: Color }
        struct Reply: Decodable { let fill, ink, tint: Color }
        let opaque = Color(fill.withAlpha(1))
        let reply = DesignCore.value(
            "hover.tooltipSurface", Request(fill: Color(fill), ink: Color(ink)),
            else: Reply(fill: opaque, ink: Color(ink.withAlpha(1)), tint: Color(fill.withAlpha(Self.maximumTintAlpha))))
        self.fill = reply.fill.rgb
        self.ink = reply.ink.rgb
        tint = reply.tint.rgb
    }

    /// The surface for a theme.
    public init(_ tokens: ThemeTokens, lift: Double) {
        self.init(fill: tokens.opaqueOverlayFill(lift: lift), ink: tokens.textPrimary)
    }

    /// `ink`'s contrast over `tint` on the worst backdrop: pure black or pure white.
    public static func worstContrast(ink: ThemeRGB, tint: ThemeRGB) -> Double {
        let black = ThemeRGB(hex: 0x000000)
        let white = ThemeRGB(hex: 0xFFFFFF)
        return min(ink.contrast(with: tint.composited(over: black)), ink.contrast(with: tint.composited(over: white)))
    }
}
