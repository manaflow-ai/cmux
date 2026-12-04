public import AppKit
public import CmuxNextDesignTokens

/// The look of every menu and menu-like popover at once (Debug Settings `menus.style`, Cmd-Shift-P
/// "Menu Style: …"): the drawn menus (``GlassMenu``: the account menu, the browser's More, the sidebar
/// group menu), the popovers on ``Glass/makeMenuPanel(content:cornerRadius:interactive:)`` (page info,
/// extensions, the Chief card, the group editors) and the page menus (their tokens through ``WebTheme``).
/// Standard right-click menus stay the system's `NSMenu` (Lawrence's rule, ``GlassMenu``), in every style.
/// Lawrence, 2026-12-03: "can we redesign appearance of all of these menus?
/// ... show me dev build with debug that lets me switch between all the different variations".
///
/// ``current`` is today's look exactly; every other case is one complete direction (``spec``). Every
/// style opens in one frame and closes with the measured macOS fade (``MenuDismissMotion``).
public nonisolated enum MenuStyle: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// Today's menus, unchanged: the baseline.
    case current
    /// Apple's macOS 26 menus: the system Liquid Glass with a light veil, concentric corners and a soft pill.
    case liquidGlass
    /// As close to `NSMenu` as cmux can draw: the menu material, AppKit's metrics, the accent highlight.
    case native
    /// For long menus and power users: smaller type, 20 pt rows, tighter padding.
    case compact
    /// Calm and roomy, iPadOS-like: 30 pt rows, larger type, a rounder card.
    case spacious
    /// No icons: type and spacing carry the menu, separators become gaps.
    case textOnly
    /// No blur at all: an opaque card with a crisp hairline and shadow, for legibility over busy pages.
    case solid
    /// Liquid Glass tinted with the theme accent, an accent highlight with on-accent text.
    case tintedGlass
    /// Strongest legibility: opaque, a visible edge, an inverted highlight.
    case highContrast

    public var tunableTitle: String { title }

    /// The name the switcher and the gallery show.
    public var title: String {
        switch self {
        case .current: "Current"
        case .liquidGlass: "Liquid Glass"
        case .native: "Native macOS"
        case .compact: "Compact"
        case .spacious: "Spacious"
        case .textOnly: "Text Only"
        case .solid: "Solid"
        case .tintedGlass: "Tinted Glass"
        case .highContrast: "High Contrast"
        }
    }

    /// One line on why the style exists (the gallery's caption).
    public var rationale: String {
        switch self {
        case .current: "Today's menus, unchanged."
        case .liquidGlass: "Apple's macOS 26 direction: real system glass, concentric corners, a quiet pill."
        case .native: "Feels exactly like the system's own menus: menu material, accent highlight."
        case .compact: "More rows per glance for long menus; 20 pt rows and 12 pt type."
        case .spacious: "Calm and touch-friendly; 30 pt rows, 14 pt type, a rounder card."
        case .textOnly: "Type carries the menu: no icons, gaps instead of lines."
        case .solid: "No blur: crisp and legible over any page or terminal."
        case .tintedGlass: "Glass that carries the theme's accent; the highlight is the accent."
        case .highContrast: "Strongest legibility: opaque, a visible edge, inverted highlight."
        }
    }

    /// The style in use now (``DesignSettings/menuStyle``), or the one a gallery card is being made in.
    @MainActor public static var active: MenuStyle {
        DesignSettings.shared.menuSurfaces.renderOverride ?? DesignSettings.shared.menuStyle
    }

    /// Makes menus in `style` for the length of `body`: their rows, type and card keep it after a
    /// later switch (``MenuStyleSurfaces`` pins the card).
    @MainActor public static func rendering<T>(_ style: MenuStyle, _ body: () throws -> T) rethrows -> T {
        let surfaces = DesignSettings.shared.menuSurfaces
        let previous = surfaces.renderOverride
        surfaces.renderOverride = style
        defer { surfaces.renderOverride = previous }
        return try body()
    }

    /// Debug Settings > Glass, "Menu style gallery": opens the gallery on a sample menu (`debug.tunables`
    /// drives it in captures). Off closes it.
    public static let galleryTunable = Tunable<MenuStyleGallerySample>.choice(
        "menus.gallery", .glass, "Menu style gallery",
        help: "Shows one sample menu in every menu style side by side.", default: .off, code: "MenuStyle.galleryTunable")

    /// Debug Settings > Glass, "Menu style gallery appearance": the gallery window's light or dark.
    public static let galleryAppearanceTunable = Tunable<MenuStyleGalleryAppearance>.choice(
        "menus.galleryAppearance", .glass, "Menu style gallery appearance",
        help: "The gallery window's appearance.", default: .system, code: "MenuStyle.galleryAppearanceTunable")

    /// Debug Settings > Glass, "Menu style". The App follows the store into ``DesignSettings/menuStyle``.
    public static let tunable = Tunable<MenuStyle>.choice(
        "menus.style", .glass, "Menu style",
        help: "The look of every menu and menu-like popover cmux draws (drawn menus, popovers, page menus); right-click menus stay the system's. Applies at once.",
        default: .current, code: "MenuStyle.tunable")
}

extension DesignSettings {
    /// The menu look in effect: the theme file's (``menuLook``) under the style's overrides (``MenuStyleSpec/look(over:)``).
    public var effectiveMenuLook: MenuLook { menuStyle.spec.look(over: menuLook) }
}

/// The gallery's sample menus (``MenuStyleGallery``), or off.
public nonisolated enum MenuStyleGallerySample: String, Sendable, CaseIterable, Hashable, TunableChoice {
    case off, groupMenu, browserMenu, accountMenu, pageInfo, extensions, chief

    public var tunableTitle: String { title }

    public var title: String {
        switch self {
        case .off: "Off"
        case .groupMenu: "Sidebar group"
        case .browserMenu: "Browser More"
        case .accountMenu: "Account"
        case .pageInfo: "Site info"
        case .extensions: "Extensions"
        case .chief: "Chief"
        }
    }

    /// Every sample (not off).
    public static var samples: [MenuStyleGallerySample] { allCases.filter { $0 != .off } }
}

/// The gallery window's appearance.
public nonisolated enum MenuStyleGalleryAppearance: String, Sendable, CaseIterable, Hashable, TunableChoice {
    case system, dark, light

    public var tunableTitle: String { rawValue.capitalized }
}
