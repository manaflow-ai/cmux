public import AppKit
public import CmuxNextDesignTokens

/// The look of every menu and menu-like popover at once (Debug Settings `menus.style`, Cmd-Shift-P
/// "Menu Style: …"): the drawn menus (``GlassMenu``: the account menu, the browser's More, the sidebar
/// group menu), the popovers on ``Glass/makeMenuPanel(content:cornerRadius:interactive:)`` (page info,
/// extensions, the Chief card, the group editors) and the page menus (their tokens through ``WebTheme``).
/// The sidebar's workspace and group menus take the style from the "…" button and from a right-click alike
/// (Lawrence, 2026-12-03: "we should make them all reuse same thing"); every other standard right-click menu
/// stays the system's `NSMenu` (Lawrence's rule, ``GlassMenu``), in every style.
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

    /// Debug Settings > Glass, "Menu style gallery compares": styles, or the text boxes.
    public static let galleryCompareTunable = Tunable<MenuStyleGalleryCompare>.choice(
        "menus.galleryCompare", .glass, "Menu style gallery compares",
        help: "What the gallery's cards compare: every style, or every text box (idle or searching).", default: .styles,
        code: "MenuStyle.galleryCompareTunable")

    /// Debug Settings > Glass, "Menu style gallery demo": plays the real menu (for recordings).
    public static let galleryDemoTunable = Tunable<MenuStyleGalleryDemo>.choice(
        "menus.galleryDemo", .glass, "Menu style gallery demo",
        help: "Opens the sample menu live in the gallery and opens its submenu or types into its search.", default: .off,
        code: "MenuStyle.galleryDemoTunable")

    /// Debug Settings > Glass, "Menu style gallery appearance": the gallery window's light or dark.
    public static let galleryAppearanceTunable = Tunable<MenuStyleGalleryAppearance>.choice(
        "menus.galleryAppearance", .glass, "Menu style gallery appearance",
        help: "The gallery window's appearance.", default: .system, code: "MenuStyle.galleryAppearanceTunable")

    /// Debug Settings > Glass, "Menu style". The App follows the store into ``DesignSettings/menuStyle``.
    public static let tunable = Tunable<MenuStyle>.choice(
        "menus.style", .glass, "Menu style",
        help: "The look of every menu and menu-like popover cmux draws (drawn menus, popovers, page menus); the sidebar's workspace and group menus take it from a right-click too; other right-click menus stay the system's. Applies at once.",
        default: .current, code: "MenuStyle.tunable")

    /// Whether the Debug switches are live (DEV and NIGHTLY: the tunable store is active). Release and RC
    /// keep Current and show no switch.
    public static var debugSwitchesShow: Bool { TunableStore.shared.isActive }
}

extension DesignSettings {
    /// The menu look in effect: the theme file's (``menuLook``) under the style's overrides (``MenuStyleSpec/look(over:)``).
    public var effectiveMenuLook: MenuLook { menuStyle.spec.look(over: menuLook) }

    /// Whether the sidebar's menus open drawn: the setting, or any menu style but Current (so a style reaches
    /// the workspace and group menus, their name box and search included, ``GlassMenuHeaderView``).
    public var drawsSidebarMenus: Bool { sidebarDrawnMenus || menuStyle != .current }
}

/// The gallery's sample menus (``MenuStyleGallery``), or off.
public nonisolated enum MenuStyleGallerySample: String, Sendable, CaseIterable, Hashable, TunableChoice {
    case off, workspaceMenu, groupMenu, browserMenu, accountMenu, pageInfo, extensions, chief

    public var tunableTitle: String { title }

    public var title: String {
        switch self {
        case .off: "Off"
        case .workspaceMenu: "Workspace"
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

    /// Whether the sample has the name box and colors on top (the sidebar's workspace and group menus).
    public var hasHeader: Bool { self == .workspaceMenu || self == .groupMenu }
}

/// What the gallery's cards compare (Debug `menus.galleryCompare`).
public nonisolated enum MenuStyleGalleryCompare: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// One card per menu style.
    case styles
    /// One card per text box (``MenuHeaderField``), in the style in use.
    case textBox
    /// The same, with "mo" typed: what each one's search shows.
    case textBoxSearch

    public var tunableTitle: String {
        switch self {
        case .styles: "Styles"
        case .textBox: "Text Box"
        case .textBoxSearch: "Text Box, Searching"
        }
    }
}

/// A live demo the gallery plays with the real menu (Debug `menus.galleryDemo`), for recordings.
public nonisolated enum MenuStyleGalleryDemo: String, Sendable, CaseIterable, Hashable, TunableChoice {
    case off
    /// Opens the sample menu and rests the pointer on its submenu row, in the submenu motion in use.
    case submenu
    /// Opens the sample menu and types "mov" into its search, a letter at a time.
    case search

    public var tunableTitle: String { rawValue.capitalized }
}

/// The gallery window's appearance.
public nonisolated enum MenuStyleGalleryAppearance: String, Sendable, CaseIterable, Hashable, TunableChoice {
    case system, dark, light

    public var tunableTitle: String { rawValue.capitalized }
}
