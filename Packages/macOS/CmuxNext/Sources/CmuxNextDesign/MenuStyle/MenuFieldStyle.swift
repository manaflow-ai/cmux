public import AppKit
public import CmuxNextDesignTokens

/// A Debug menu choice the command palette lists (Cmd-Shift-P "<name>: <value>"), one row per value.
public nonisolated protocol MenuDebugChoice: CaseIterable, RawRepresentable, Equatable, Sendable where RawValue == String {
    /// The value's name in the palette.
    var title: String { get }
    /// One line on the value.
    var summary: String { get }
    /// The value in effect.
    @MainActor static var current: Self { get }
    /// Makes this the value in effect (and remembers it, Debug Settings).
    @MainActor func choose()
}

/// The text box at the top of a drawn menu that names its subject: the sidebar's workspace and group menus
/// (``MenuIdentityHeaderView``'s name and colors, hosted by ``GlassMenu``). Debug Settings `menus.headerField`,
/// Cmd-Shift-P "Menu Text Box: …". Lawrence, 2026-12-03: "we need to support both rename + search in here
/// somehow. textbox at top. for textbox at top, i want to see many variations."
public nonisolated enum MenuHeaderField: String, Sendable, CaseIterable, Hashable, TunableChoice, MenuDebugChoice {
    /// Today's: the name in a field; typing renames, Return or closing the menu keeps it. No search.
    case rename
    /// One box for both: it holds the name; typing filters every row (submenus too) and the first row
    /// becomes "Rename to …". Return runs the lit row.
    case unified
    /// The name field as today, and a search field of its own under the colors.
    case searchBelow
    /// Search comes first: the box is a search field with the focus; the name is a title above it, and its
    /// pencil turns it into the rename field.
    case searchFirst
    /// The name field with a search button at its end: the button (or ⌘F) turns the same box into search.
    case toggle
    /// No box until you type: the name is a title (its pencil renames), and typing on the rows filters them,
    /// the query shown where the box would be.
    case typeToFilter

    public var tunableTitle: String { title }

    public var title: String {
        switch self {
        case .rename: "Rename Only"
        case .unified: "Rename or Search"
        case .searchBelow: "Name, Then Search"
        case .searchFirst: "Search First"
        case .toggle: "Search Button"
        case .typeToFilter: "Type to Filter"
        }
    }

    /// One line on what the box does (the gallery's caption).
    public var rationale: String {
        switch self {
        case .rename: "Today's: the name in a box; typing renames. No search."
        case .unified: "One box: type to search every row; the first row renames to what you typed."
        case .searchBelow: "Two boxes: the name as today, a search box under the colors."
        case .searchFirst: "The search box has the focus; the name is a title with a pencil to rename."
        case .toggle: "The name box with a search button at its end (or ⌘F) that turns it into search."
        case .typeToFilter: "No box: the name is a title; typing on the rows filters them."
        }
    }

    public var summary: String { rationale }
    @MainActor public static var current: MenuHeaderField { tunable.value }
    @MainActor public func choose() { _ = TunableStore.shared.set(Self.tunable.key, tunableValue) }

    /// Whether typing in the name box itself searches (the name is a query until the Rename row runs).
    public var nameBoxSearches: Bool { self == .unified }

    /// The box in effect: the gallery's card, else the Debug choice.
    @MainActor public static var active: MenuHeaderField {
        DesignSettings.shared.menuSurfaces.headerFieldOverride ?? tunable.value
    }

    /// Debug Settings > Glass, "Menu text box".
    public static let tunable = Tunable<MenuHeaderField>.choice(
        "menus.headerField", .glass, "Menu text box",
        help: "The text box at the top of the sidebar's workspace and group menus: rename, search, or both. Applies to the next menu that opens.",
        default: .unified, code: "MenuHeaderField.tunable")
}

/// How a submenu opens when the pointer rests on its row (Debug Settings `menus.submenuMotion`, Cmd-Shift-P
/// "Submenu Motion: …"). ``system`` is the macOS menu as measured on macOS 26 (``MenuDismissMotion``): a
/// 215 ms rest, then the submenu in one frame. The others are variations to compare; the Right key always
/// opens at once, as in the system menu.
public nonisolated enum SubmenuMotion: String, Sendable, CaseIterable, Hashable, TunableChoice, MenuDebugChoice {
    /// The system menu's: the 215 ms rest, then one frame.
    case system
    /// No rest: the submenu the moment the pointer reaches its row, in one frame (cmux until now).
    case immediate
    /// The rest, then a 100 ms fade in.
    case fade
    /// The rest, then a 150 ms fade and 8 pt slide out of the parent menu.
    case slide
    /// The rest, then a 150 ms fade and grow from 96 % at the row.
    case grow

    public var tunableTitle: String { title }

    public var title: String {
        switch self {
        case .system: "macOS (Rest, Then Instant)"
        case .immediate: "Immediate"
        case .fade: "Fade In"
        case .slide: "Slide Out"
        case .grow: "Grow"
        }
    }

    public var summary: String {
        switch self {
        case .system: "As the system menu: a 215 ms rest on the row, then the submenu in one frame."
        case .immediate: "No rest: the submenu the moment the pointer reaches its row, in one frame."
        case .fade: "The rest, then a 100 ms fade in."
        case .slide: "The rest, then a 150 ms fade and slide out of the parent menu."
        case .grow: "The rest, then a 150 ms fade and grow."
        }
    }
    @MainActor public static var current: SubmenuMotion { tunable.value }
    @MainActor public func choose() { _ = TunableStore.shared.set(Self.tunable.key, tunableValue) }

    /// How long the pointer rests on a submenu row before it opens (and on another row before an open
    /// submenu closes).
    @MainActor public var hoverDelay: Duration { self == .immediate ? .zero : .milliseconds(Int(MenuDismissMotion.measuredSubmenuHoverDelay * 1000)) }

    /// The open's length; zero opens in one frame.
    public var duration: CFTimeInterval {
        switch self {
        case .system, .immediate: 0
        case .fade: 0.1
        case .slide, .grow: 0.15
        }
    }

    @MainActor public static var active: SubmenuMotion { tunable.value }

    /// Debug Settings > Glass, "Submenu motion".
    public static let tunable = Tunable<SubmenuMotion>.choice(
        "menus.submenuMotion", .glass, "Submenu motion",
        help: "How a drawn menu's submenu opens when the pointer rests on its row. macOS is the system menu as measured.",
        default: .system, code: "SubmenuMotion.tunable")
}
