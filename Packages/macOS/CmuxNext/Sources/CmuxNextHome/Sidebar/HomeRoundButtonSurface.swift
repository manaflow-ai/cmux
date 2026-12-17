import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextHomeModel

/// The Chief page's round buttons (Chats, compose) in Debug Settings > Home > Chief surfaces, live
/// (Aziz 2026-12-16, a design prototype). Glass keeps the system's Liquid Glass bezel; the others
/// draw a borderless button on its own opaque disc: a tone step (solid), a hairline ring (outline),
/// nothing but the glyph (flat) or a card on a small shadow (elevated). Lit (Chats while the list
/// shows) is the accent in each look's own way. A change of the choice reaches it through
/// `HomeSidebarSplitView.followHomeTunables`, which owns both buttons.
@MainActor
final class HomeRoundButtonSurface {
    private weak var button: NSButton?
    /// Lit: the accent fill (solid, elevated), ring (outline) or glyph (flat); glass tints the glyph.
    var lit = false { didSet { if lit != oldValue { apply() } } }

    init(button: NSButton) {
        self.button = button
        button.wantsLayer = true
        apply()
    }

    /// Paints the button in the chosen look; also on an appearance change (the buttons call it).
    func apply() {
        guard let button, let layer = button.layer else { return }
        let style = HomeTunables.surfaceStyle.value
        let side = min(button.bounds.width, button.bounds.height)
        layer.masksToBounds = false
        layer.cornerRadius = side / 2 // radius-allow: a round button is a circle, as the glass bezel it replaces (borderShape .circle)
        guard style != .glass else {
            if #available(macOS 26, *) {
                button.isBordered = true
                button.bezelStyle = .glass
                button.borderShape = .circle
            } else {
                button.isBordered = true
                button.bezelStyle = .circular
            }
            layer.backgroundColor = nil
            layer.borderWidth = 0
            layer.shadowOpacity = 0
            // Today's glass lit look, unchanged.
            button.contentTintColor = lit ? .controlAccentColor : nil
            return
        }
        // A plain bezel, as the composer's borderless buttons (Materials.swift). Only on a change: apply
        // runs on every layout. Leaving the glass bezel drops the glyph it drew (the first Glass to Solid
        // switch in light showed bare discs until a second apply, the real app 2026-12-17), so the button
        // takes its image again after the bezel changes and draws it the plain bezel's way.
        if button.isBordered || button.bezelStyle != .regularSquare {
            button.isBordered = false
            button.bezelStyle = .regularSquare
            let image = button.image
            button.image = nil
            button.image = image
        }
        defer { button.needsDisplay = true }
        button.performWithTheme {
            let dark = button.themeTokens.isDark
            let base = Palette.windowBackground.withAlphaComponent(1)
            func step(_ amount: CGFloat) -> NSColor { base.blended(withFraction: amount, of: dark ? .white : .black) ?? base }
            // Resolved here, in the button's theme: a dynamic colour set as the tint resolves again later
            // against the window's appearance, which is not the theme's (dark Solid's glyphs vanished).
            func fixed(_ c: NSColor) -> NSColor { NSColor(cgColor: c.cgColor) ?? c }
            let accent = fixed(Palette.accentFill)
            // The lit glyph is the accent's own foreground: a monochrome theme's accent is white in dark.
            let onAccent = fixed(Palette.onAccent)
            let text = fixed(Palette.textPrimary)
            let pixel = 1 / max(1, button.window?.backingScaleFactor ?? 2)
            layer.shadowOpacity = 0
            layer.borderWidth = 0
            switch style {
            case .glass:
                break
            case .solid:
                layer.backgroundColor = (lit ? accent : step(dark ? 0.14 : 0.08)).cgColor
                button.contentTintColor = lit ? onAccent : text
            case .outline:
                layer.backgroundColor = nil
                layer.borderWidth = lit ? 1.5 : pixel * 2
                layer.borderColor = (lit ? accent : step(dark ? 0.28 : 0.2)).cgColor
                button.contentTintColor = lit ? accent : text
            case .flat:
                layer.backgroundColor = nil
                button.contentTintColor = lit ? accent : fixed(Palette.textSecondary)
            case .elevated:
                layer.backgroundColor = (lit ? accent : dark ? step(0.14) : .white).cgColor
                layer.borderWidth = dark || lit ? 0 : pixel
                layer.borderColor = step(0.08).cgColor
                layer.shadowColor = NSColor.black.cgColor
                layer.shadowOpacity = dark ? 0.5 : 0.16
                layer.shadowRadius = 3
                layer.shadowOffset = CGSize(width: 0, height: -1)
                layer.shadowPath = CGPath(ellipseIn: button.bounds, transform: nil)
                button.contentTintColor = lit ? onAccent : text
            }
        }
    }
}
