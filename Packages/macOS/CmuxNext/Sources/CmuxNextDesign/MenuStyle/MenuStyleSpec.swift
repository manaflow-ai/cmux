public import AppKit

/// One ``MenuStyle``'s numbers: the card's material, corner, edge and shadow, the rows' height, padding,
/// type and highlight, icons and separators. Nil (or ``Highlight/current``, ``Material/current``) keeps
/// today's value, so ``MenuStyle/current`` is all nils and changes nothing.
public nonisolated struct MenuStyleSpec: Sendable, Equatable {
    /// The card's material.
    public enum Material: Sendable, Equatable {
        /// Today's: the App's glass at the menu level under the theme veil.
        case current
        /// The system Liquid Glass (`NSGlassEffectView`) under `veil` times today's veil; the menu
        /// material blur before macOS 26.
        case systemGlass(veil: CGFloat)
        /// The system menu material (`NSVisualEffectView.Material.menu`, behind the window), no veil.
        case menuMaterial
        /// An opaque card in the theme's popup surface.
        case solid
        /// Liquid Glass with the theme accent laid on it at `accent` and the theme veil at `veil` times today's.
        case tintedGlass(accent: CGFloat, veil: CGFloat)
    }

    /// The highlighted row's fill and ink.
    public enum Highlight: Sendable, Equatable {
        /// Today's gray hover fill, the row's own ink.
        case current
        /// The theme text at `share` as the fill, the row's own ink.
        case neutral(share: CGFloat)
        /// The theme accent, its on-accent ink for the row's text and icons.
        case accent
        /// The system accent (`NSColor.controlAccentColor`) with white ink: the system menu's own highlight.
        case systemAccent
        /// The theme text as the fill, the theme background as the ink.
        case inverse
    }

    public var material: Material = .current
    /// The card's corner; nil: today's.
    public var cornerRadius: CGFloat?
    /// The padding around the rows, which is the highlight's inset from the edges; nil: today's 5.
    public var padding: CGFloat?
    /// A one-line row's height; nil: today's row.
    public var rowHeight: CGFloat?
    /// The highlight's corner; nil: concentric with the card (its corner less the padding, never under 4).
    public var highlightRadius: CGFloat?
    public var highlight: Highlight = .current
    /// The row title's size at Text Size 100%; nil: today's body.
    public var fontSize: CGFloat?
    public var fontWeight: NSFont.Weight = .regular
    public var showsIcons = true
    public var separator: MenuLook.Separator = .standard
    public var shortcuts: MenuLook.Ink = .standard
    /// The card's edge, as a share of the text; nil: today's.
    public var borderOpacity: CGFloat?
    /// The edge's width in points (drawn only with ``borderOpacity``).
    public var borderWidth: CGFloat = 1
    public var shadow: MenuLook.Shadow = .standard

    public init() {}

    /// The highlight's corner in effect for a card of `radius` with `padding`.
    public func resolvedHighlightRadius(cardRadius radius: CGFloat, padding: CGFloat) -> CGFloat {
        highlightRadius ?? max(4, radius - padding)
    }

    /// The theme look under this spec's overrides: each value the spec sets wins, the file's stays for the rest.
    public func look(over base: MenuLook) -> MenuLook {
        var look = base
        if let cornerRadius { look.cornerRadius = cornerRadius }
        if let padding { look.padding = padding }
        if let rowHeight { look.rowHeight = rowHeight }
        if cornerRadius != nil || padding != nil || highlightRadius != nil {
            let radius = cornerRadius ?? base.cornerRadius ?? GlassMenuMaterial.defaultCornerRadius
            look.highlightRadius = resolvedHighlightRadius(cardRadius: radius, padding: padding ?? base.resolvedPadding)
        }
        if separator != .standard { look.separator = separator }
        if shortcuts != .standard { look.shortcuts = shortcuts }
        if let borderOpacity { look.borderOpacity = borderOpacity }
        if shadow != .standard { look.shadow = shadow }
        return look
    }

    /// The page tokens this spec sets beyond the look's (webviews ui/popupSurface.css "Menu style tokens"):
    /// the hover fill and ink, the type size, whether icons draw, the card fill. Unset keys send nothing.
    public var webVariables: [String: String] {
        var vars: [String: String] = [:]
        switch highlight {
        case .current: break
        case .neutral(let share): vars["--menu-hover-fill"] = "color-mix(in srgb, currentColor \(Int((share * 100).rounded()))%, transparent)"
        case .systemAccent:
            vars["--menu-hover-fill"] = "AccentColor"
            vars["--menu-hover-ink"] = "white"
        case .accent:
            vars["--menu-hover-fill"] = "var(--cmux-accent)"
            vars["--menu-hover-ink"] = "var(--cmux-on-accent)"
        case .inverse:
            vars["--menu-hover-fill"] = "var(--cmux-text, CanvasText)"
            vars["--menu-hover-ink"] = "var(--cmux-surface, Canvas)"
        }
        if highlight != .current { vars["--menu-style-hover"] = "set" }
        if fontSize != nil || fontWeight != .regular {
            vars["--menu-style-type"] = "set"
            vars["--menu-font-size"] = fontSize.map { "calc(\(Int($0))px * var(--cmux-interface-scale, 1))" } ?? "var(--text-control)"
            vars["--menu-font-weight"] = fontWeight == .medium ? "500" : fontWeight == .regular ? "400" : "600"
        }
        if !showsIcons { vars["--menu-style-icons"] = "none" }
        switch material {
        case .solid:
            vars["--menu-style-fill"] = "set"
            vars["--menu-fill"] = "var(--surface-popup, var(--cmux-surface, Canvas))"
        case .tintedGlass(let accent, _):
            vars["--menu-style-fill"] = "set"
            vars["--menu-fill"] = "color-mix(in srgb, var(--cmux-accent) \(Int((accent * 100).rounded()))%, transparent)"
        default: break
        }
        if borderOpacity != nil {
            vars["--menu-style-border"] = "set"
            vars["--menu-border-width"] = "\(borderWidth)px"
        }
        return vars
    }
}

nonisolated extension MenuStyle {
    /// The style's numbers. Rows and corners follow the menu grid (``MenuMetrics``); each corner is
    /// concentric with its highlight unless the style says otherwise.
    public var spec: MenuStyleSpec {
        var s = MenuStyleSpec()
        switch self {
        case .current:
            break
        case .liquidGlass:
            // macOS 26 menus: glass, 12 pt corner around a 6 pt inset, so the pill's corner is 6 (concentric),
            // 24 pt rows, a quiet neutral pill, separators at half ink, the glass's own soft shadow.
            s.material = .systemGlass(veil: 0.55)
            s.cornerRadius = 12
            s.padding = 6
            s.rowHeight = 24
            s.highlight = .neutral(share: 0.11)
            s.separator = .subtle
            s.shortcuts = .muted
            s.shadow = .subtle
        case .native:
            // NSMenu on macOS 26/27 as measured from its screenshots: the menu material, 24 pt rows,
            // a 5 pt inset and 5 pt highlight corner, the accent highlight with white text, a 10 pt card corner.
            s.material = .menuMaterial
            s.cornerRadius = 10
            s.padding = 5
            s.rowHeight = 24
            s.highlightRadius = 5
            s.highlight = .systemAccent
            s.fontSize = 13
            s.shortcuts = .muted
        case .compact:
            s.cornerRadius = 8
            s.padding = 4
            s.rowHeight = 20
            s.highlightRadius = 4
            s.highlight = .neutral(share: 0.10)
            s.fontSize = 12
            s.separator = .subtle
        case .spacious:
            s.material = .systemGlass(veil: 0.8)
            s.cornerRadius = 18
            s.padding = 8
            s.rowHeight = 30
            s.highlight = .neutral(share: 0.09)
            s.fontSize = 14
            s.shadow = .strong
        case .textOnly:
            s.cornerRadius = 10
            s.padding = 6
            s.rowHeight = 26
            s.highlight = .neutral(share: 0.08)
            s.fontWeight = .medium
            s.showsIcons = false
            s.separator = .none
            s.shortcuts = .muted
        case .solid:
            s.material = .solid
            s.cornerRadius = 8
            s.padding = 5
            s.rowHeight = 24
            s.highlight = .neutral(share: 0.10)
            s.borderOpacity = 0.16
            s.shadow = .strong
        case .tintedGlass:
            s.material = .tintedGlass(accent: 0.16, veil: 0.6)
            s.cornerRadius = 14
            s.padding = 6
            s.rowHeight = 24
            s.highlight = .accent
            s.separator = .subtle
        case .highContrast:
            s.material = .solid
            s.cornerRadius = 8
            s.padding = 4
            s.rowHeight = 24
            s.highlightRadius = 4
            s.highlight = .inverse
            s.fontWeight = .medium
            s.borderOpacity = 0.5
            s.borderWidth = 1.5
            s.shadow = .strong
        }
        return s
    }
}
