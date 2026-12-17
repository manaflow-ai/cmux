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
    /// The glyph in the looks without glass. Leaving the glass bezel drops the button's own glyph until
    /// a later repaint (Glass to Solid or Elevated showed bare discs, the real app, light, 2026-12-17),
    /// so those looks take the image off the button and draw it here, where no bezel change reaches it.
    private let glyph = HomeRoundButtonGlyph()
    private var symbol: NSImage?
    /// Lit: the accent fill (solid, elevated), ring (outline) or glyph (flat); glass tints the glyph.
    var lit = false { didSet { if lit != oldValue { apply() } } }

    init(button: NSButton) {
        self.button = button
        button.wantsLayer = true
        symbol = button.image
        glyph.autoresizingMask = [.width, .height]
        glyph.isHidden = true
        button.addSubview(glyph)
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
            glyph.isHidden = true
            if button.image == nil { button.image = symbol }
            // Today's glass lit look, unchanged.
            button.contentTintColor = lit ? .controlAccentColor : nil
            return
        }
        // A plain bezel, as the composer's borderless buttons (Materials.swift). Only on a change: apply
        // runs on every layout.
        if button.isBordered || button.bezelStyle != .regularSquare {
            button.isBordered = false
            button.bezelStyle = .regularSquare
        }
        if let image = button.image { symbol = image; button.image = nil }
        glyph.image = symbol
        glyph.frame = button.bounds
        glyph.isHidden = false
        button.contentTintColor = nil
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
                glyph.contentTintColor = lit ? onAccent : text
            case .outline:
                layer.backgroundColor = nil
                layer.borderWidth = lit ? 1.5 : pixel * 2
                layer.borderColor = (lit ? accent : step(dark ? 0.28 : 0.2)).cgColor
                glyph.contentTintColor = lit ? accent : text
            case .flat:
                layer.backgroundColor = nil
                glyph.contentTintColor = lit ? accent : fixed(Palette.textSecondary)
            case .elevated:
                layer.backgroundColor = (lit ? accent : dark ? step(0.14) : .white).cgColor
                layer.borderWidth = dark || lit ? 0 : pixel
                layer.borderColor = step(0.08).cgColor
                layer.shadowColor = NSColor.black.cgColor
                layer.shadowOpacity = dark ? 0.5 : 0.16
                layer.shadowRadius = 3
                layer.shadowOffset = CGSize(width: 0, height: -1)
                layer.shadowPath = CGPath(ellipseIn: button.bounds, transform: nil)
                glyph.contentTintColor = lit ? onAccent : text
            }
        }
    }
}

/// The round button's glyph outside glass: shows the symbol centred and leaves every click to the button.
private final class HomeRoundButtonGlyph: NSImageView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        imageScaling = .scaleNone
        imageAlignment = .alignCenter
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
