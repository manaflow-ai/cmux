import AppKit
import CmuxNextDesign

/// The agent composer's material, as the changelog page painted it on the Updated card (webviews
/// `ui/glass/composerMaterial.css`, raised on the card by `updateSurfaces.css`), so the native card is the
/// composer's twin beside it (Leo 2026-11-07: "the border styles, the glass intensity is different"):
/// - fill: the composer's solid (a light theme's page lifted toward white, 35% page; a dark one's page a 7%
///   step toward the text) at the card's 84%, opaque under Reduce Transparency;
/// - edge: the text at 22% over the page, one hairline, none under Borders: none;
/// - rim: a hairline of light inside the edge, white at 70% top / 35% bottom (light) or 22% / 8% (dark).
@MainActor
struct UpdatedCardMaterial {
    let fill: NSColor
    let edge: NSColor?
    let rimTop: NSColor?
    let rimBottom: NSColor?

    init(appearance: NSAppearance) {
        let tokens = ThemeScope.app.tokens
        let dark = tokens.isDark
        let page = Self.srgb(tokens.surfaceBackground.withAlpha(1).nsColor)
        let text = Self.srgb(tokens.textPrimary.nsColor)
        let solid = dark ? page.blended(withFraction: 0.07, of: text) ?? page
                         : page.blended(withFraction: 0.65, of: .white) ?? page
        let opaque = OverlayMaterial.current == .opaque
        fill = solid.withAlphaComponent(opaque ? 1 : 0.84)
        let pageAlpha = tokens.surfaceBackground.alpha
        // Mixed toward the page, so on an opaque theme it is the composer's line, not a fainter one.
        let mixed = pageAlpha >= 0.99 ? page.blended(withFraction: 0.22, of: text) : text.withAlphaComponent(0.22)
        edge = Borders.drawsLines ? mixed : nil
        rimTop = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.70)
        rimBottom = NSColor.white.withAlphaComponent(dark ? 0.08 : 0.35)
    }

    private static func srgb(_ color: NSColor) -> NSColor { color.usingColorSpace(.sRGB) ?? color }
}
