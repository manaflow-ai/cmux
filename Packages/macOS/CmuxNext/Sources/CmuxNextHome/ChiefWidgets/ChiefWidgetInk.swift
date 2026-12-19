#if DEBUG
import AppKit
import CmuxHomeCore
import CmuxNextDesign

/// DEBUG ONLY (Chief Widgets Gallery): the colors and fonts a card draws with, from one look's
/// theme tokens, so a light and a dark column can sit side by side in one window. Quiet by default:
/// grays for everything, the theme's accent only on the one primary button and a picked option,
/// the status colors only on a dot or a tone glyph.
struct ChiefWidgetInk {
    let dark: Bool
    let tokens: ThemeTokens

    static let light = ChiefWidgetInk(dark: false, tokens: ThemeTokens.derive(from: ThemeInput(background: ThemeRGB(hex: 0xFFFFFF),
                                                                                                foreground: ThemeRGB(hex: 0x1D1F21))))
    static let dark = ChiefWidgetInk(dark: true, tokens: ThemeTokens.fallback)

    var text: NSColor { tokens.textPrimary.nsColor }
    var secondary: NSColor { tokens.textSecondary.nsColor }
    var tertiary: NSColor { tokens.textTertiary.nsColor }
    var separator: NSColor { tokens.separator.nsColor }
    /// A quiet well: segmented tracks, chips, table header.
    var well: NSColor { (dark ? NSColor.white : NSColor.black).withAlphaComponent(dark ? 0.08 : 0.05) }
    /// The lifted lens a picked segment sits on.
    var lens: NSColor { dark ? NSColor.white.withAlphaComponent(0.16) : NSColor.white.withAlphaComponent(0.92) }
    var glassTint: NSColor { tokens.glassTint.nsColor }
    var accent: NSColor { NSColor.controlAccentColor }
    var onAccent: NSColor { .white }
    var appearance: NSAppearance? { NSAppearance(named: dark ? .darkAqua : .aqua) }

    func tone(_ tone: ChiefWidgetTone) -> NSColor {
        switch tone {
        case .neutral: secondary
        case .success: tokens.success.nsColor
        case .attention: tokens.attention.nsColor
        case .danger: tokens.danger.nsColor
        }
    }

    // Fonts: the app's type scale only.
    @MainActor var title: NSFont { Typography.system(size: TypeScale.title, weight: .semibold) }
    @MainActor var body: NSFont { Typography.system(size: TypeScale.body) }
    @MainActor var bodyStrong: NSFont { Typography.system(size: TypeScale.body, weight: .medium) }
    @MainActor var detail: NSFont { Typography.system(size: TypeScale.detail) }
    @MainActor var caption: NSFont { Typography.system(size: TypeScale.caption, weight: .medium) }
    @MainActor var mono: NSFont { Typography.system(.monospaced, size: TypeScale.detail) }
    @MainActor var digits: NSFont { Typography.system(.monospacedDigit, size: TypeScale.body) }
    @MainActor var metric: NSFont { Typography.system(.monospacedDigit, size: TypeScale.heading, weight: .semibold) }
}

/// The card's measures: the outer radius, and every inner radius derived from it (outer minus the
/// padding), so nested corners stay concentric.
struct ChiefWidgetMetrics {
    init() {}
    static let cardRadius: CGFloat = 18
    static let padding: CGFloat = 14
    static let innerRadius: CGFloat = cardRadius - padding / 2 - 2
    static let controlRadius: CGFloat = 8
    static let chipRadius: CGFloat = 6
    static let width: CGFloat = 420
}
#endif
