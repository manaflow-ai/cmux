import SwiftUI

/// One tab as the kit shows it: a card in the grid, a page behind the
/// toolbar, and the toolbar's address capsule. The client builds these from
/// its own model; the kit never stores them.
public struct TabsKitTab: Identifiable, Hashable, Sendable {
    public typealias ID = String

    public var id: ID
    /// What the tab is (web page, terminal, note, ...). The kit only uses it
    /// to pass back to the client; content, cards and menus come from the
    /// data source.
    public var kind: TabsKitTabKind
    /// Card title and accessibility name.
    public var title: String
    /// Secondary text (URL, host, working directory). Shown by the default
    /// address suggestions.
    public var subtitle: String
    /// SF Symbol for the card's title row and the default card placeholder.
    public var systemImage: String
    /// What the toolbar's address capsule shows for this tab.
    public var address: TabsKitAddress
    /// Back/forward and loading state for the toolbar.
    public var navigation: TabsKitNavigationState
    /// Which toolbar controls the tab offers.
    public var features: TabsKitTabFeatures
    /// Status bar style while the tab is on screen (nil: follow the
    /// appearance). For a web page use `TabsKitStatusBarStyle(over:)` with
    /// the page's top color.
    public var statusBarStyle: TabsKitStatusBarStyle?
    /// The page's own background at its top edge (a terminal's theme background, a chat's
    /// backdrop, a web page's under-page color). The top bar reads it for its own light or dark
    /// (chip titles that stay legible over the page); the kit draws nothing in it: what shows
    /// under the bar is the page itself, through its native scroll edge effect. Nil: the bar
    /// follows the screen's appearance.
    public var pageColor: Color?
    /// The identity of the tab's views (its page, its row above the toolbar, its chip): `id`
    /// unless the tab took over another's views. A tab opened on this device before its backend
    /// made it shows at once under a local id; when the backend's tab arrives with its own id it
    /// keeps the local one here, so the page on screen stays the same view and nothing moves.
    public var viewID: ID
    /// The group the paged strip lists the tab in (its pane): a divider stands between two
    /// neighboring chips of different groups. Nil: no group.
    public var stripGroup: String? = nil

    public init(id: ID, kind: TabsKitTabKind, title: String, subtitle: String = "", systemImage: String = "globe",
                address: TabsKitAddress, navigation: TabsKitNavigationState = TabsKitNavigationState(),
                features: TabsKitTabFeatures = .web, statusBarStyle: TabsKitStatusBarStyle? = nil, pageColor: Color? = nil,
                viewID: ID? = nil) {
        self.id = id
        self.viewID = viewID ?? id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.address = address
        self.navigation = navigation
        self.features = features
        self.statusBarStyle = statusBarStyle
        self.pageColor = pageColor
    }
}

/// An open set of tab kinds. Define your own with `TabsKitTabKind("note")`.
public struct TabsKitTabKind: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let web = TabsKitTabKind("web")
    public static let terminal = TabsKitTabKind("terminal")
}

/// The address capsule's content.
public enum TabsKitAddress: Hashable, Sendable {
    /// A page with an address. `display` is the short label (usually the
    /// host); `editingText` is what the field holds when editing starts (the
    /// full URL). `isSearch` adds the magnifying glass (a search results page).
    case url(display: String, editingText: String, isSearch: Bool = false)
    /// An empty page (a new tab's start page): a dimmed placeholder with a
    /// magnifying glass; tapping it starts editing with an empty field.
    case placeholder(String)
    /// A page without an address (a terminal, a note): title over an
    /// optional subtitle. Tapping it opens the page menu.
    case title(String, subtitle: String = "", monospaced: Bool = false)

    /// The label text the capsule shows (and the collapsed pill hugs).
    public var label: String {
        switch self {
        case .url(let display, _, _): display
        case .placeholder(let text): text
        case .title(let title, _, _): title
        }
    }
}

/// Back/forward and loading state.
public struct TabsKitNavigationState: Hashable, Sendable {
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var isLoading: Bool
    /// Load progress 0...1 (the progress line along the capsule).
    public var progress: Double
    /// The content is zoomed in past its minimum zoom. A pinch that starts
    /// then zooms the content for its whole life instead of opening the tab
    /// grid (`TabsDataSource.contentCanZoomOut` is the live read).
    public var isZoomedIn: Bool
    /// The page itself has back history (`canGoBack` may also mean Back leaves the tab).
    /// The history-style prototypes (`TabsKitHistoryStyle`) read it.
    public var canGoBackInPage: Bool

    public init(canGoBack: Bool = false, canGoForward: Bool = false, isLoading: Bool = false, progress: Double = 1, isZoomedIn: Bool = false,
                canGoBackInPage: Bool? = nil) {
        self.canGoBackInPage = canGoBackInPage ?? canGoBack
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.isLoading = isLoading
        self.progress = progress
        self.isZoomedIn = isZoomedIn
    }
}

/// Toolbar controls a tab offers.
public struct TabsKitTabFeatures: OptionSet, Hashable, Sendable {
    public var rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Back | forward capsule.
    public static let history = TabsKitTabFeatures(rawValue: 1 << 0)
    /// Reload / stop at the capsule's trailing end.
    public static let reload = TabsKitTabFeatures(rawValue: 1 << 1)
    /// Tapping the address edits it (`TabsDataSource.navigate`).
    public static let addressEditing = TabsKitTabFeatures(rawValue: 1 << 2)
    /// The page menu glyph at the capsule's leading end.
    public static let pageMenu = TabsKitTabFeatures(rawValue: 1 << 3)
    /// With the paged strip in the top bar, the source's accessory row draws the page's ‹ ›
    /// (a browser's bottom row: `[‹ ›] [address] [keyboard]`), so the kit draws no Thumb Dock.
    public static let accessoryHistory = TabsKitTabFeatures(rawValue: 1 << 4)

    /// Everything a web page has.
    public static let web: TabsKitTabFeatures = [.history, .reload, .addressEditing, .pageMenu]
}

/// Status bar content style a tab asks for.
public enum TabsKitStatusBarStyle: String, Hashable, Sendable {
    /// Dark clock and icons, for light content under the status bar.
    case darkContent
    /// Light clock and icons, for dark content under the status bar.
    case lightContent
}

/// An entry of the (+) button: one option is a plain button, several make
/// it a menu. The first option is also what a toolbar swipe past the last
/// tab and closing the last tab create.
public struct TabsKitNewTabOption: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var systemImage: String
    public var kind: TabsKitTabKind
    /// Agent ids (`claude`, `codex`) whose logos the row shows as one trio mark (`AgentTrioMark`) in
    /// place of `systemImage`, most used first: New Agent Chat. Empty: the row shows `systemImage`.
    public var agents: [String]

    public init(id: String, title: String, systemImage: String, kind: TabsKitTabKind, agents: [String] = []) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.kind = kind
        self.agents = agents
    }
}

/// What the grid's More can ask of the kit, when the host makes that menu
/// (`TabsDataSource.overviewMenu()`): the steps only the kit can take, done as from the kit's own
/// controls. The host sets it on `TabsView`'s `overviewRequest`; the kit takes it and sets it back
/// to nil.
public enum TabsKitOverviewRequest: Hashable, Sendable {
    /// A new tab of this option, as from the grid's (+).
    case newTab(TabsKitNewTabOption)
    /// Select Tabs, with no tab chosen yet, as from a card's menu.
    case selectTabs
    /// Close All Tabs: the kit asks to confirm first.
    case closeAll
}

/// A section of a system menu's rows (`TabsKitMenuRows`): the rows between two dividers, under a
/// header when it has a `title` (what the rows are about: a workspace's name over its actions).
public struct TabsKitMenuSection {
    public var title: String?
    public var items: [TabsKitMenuItem]

    public init(title: String? = nil, _ items: [TabsKitMenuItem]) {
        self.title = title
        self.items = items
    }
}

/// One row of the page menu.
public struct TabsKitMenuItem: Identifiable {
    public var id: String
    public var title: String
    public var systemImage: String
    public var isEnabled: Bool
    public var isDestructive: Bool
    /// Runs after the menu starts closing.
    public var action: @MainActor () -> Void
    /// A submenu: the page menu shows these groups in its place, under a back row titled with this
    /// row's title, as a system menu's submenu opens (`action` does not run). The tab drawer lists
    /// them inline. Empty: a plain row.
    public var children: [[TabsKitMenuItem]]
    /// What VoiceOver reads for the row when `title` is short for it: a row under a section's
    /// header that names its subject ("Rename…" under a workspace's name, read "Rename
    /// Workspace"). Nil: the title. Read by the page menu and by `TabsKitMenuRows`, where the
    /// system's menu reads a row that opens a submenu by its title all the same.
    public var accessibilityLabel: String?
    /// Drawn in place of `systemImage` by `TabsKitMenuRows` (a system menu): a picture no symbol
    /// names, such as a color's swatch. Nil: the symbol.
    public var image: Image?

    public init(id: String? = nil, title: String, systemImage: String, isEnabled: Bool = true, isDestructive: Bool = false,
                action: @escaping @MainActor () -> Void) {
        self.id = id ?? title
        self.title = title
        self.systemImage = systemImage
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
        self.action = action
        self.children = []
    }

    /// A row that opens `children` in the page menu's place.
    public init(id: String? = nil, title: String, systemImage: String, children: [[TabsKitMenuItem]]) {
        self.init(id: id, title: title, systemImage: systemImage) {}
        self.children = children.filter { !$0.isEmpty }
    }

    /// `groups` with each submenu row replaced by its rows, in place: a menu that shows no submenus
    /// (the tab drawer, the command palette).
    public static func flattened(_ groups: [[TabsKitMenuItem]]) -> [[TabsKitMenuItem]] {
        groups.flatMap { group -> [[TabsKitMenuItem]] in
            guard group.contains(where: { !$0.children.isEmpty }) else { return [group] }
            var out: [[TabsKitMenuItem]] = [[]]
            for item in group {
                if item.children.isEmpty { out[out.count - 1].append(item) } else { out += flattened(item.children) + [[]] }
            }
            return out
        }.filter { !$0.isEmpty }
    }
}

/// Where a tab's menu opens (`TabsDataSource.pageMenu(for:from:)`): the same tab can offer a
/// different list in each place.
public enum TabsKitMenuSurface: Hashable, Sendable {
    /// The drawer that opens out of the active chip of the paged strip (`TabDrawer`).
    case tabDrawer
    /// The page menu: the bar's capsule, or a page's own row (`TabsKitContentContext.openPageMenu`).
    /// `besideDrawer`: the paged strip is on screen, so the tab's drawer is one tap away too.
    case pageMenu(besideDrawer: Bool)
}

public extension TabsKitMenuItem {
    /// The tab drawer's bar for a menu, by the drawer's own rule: the first three rows of the
    /// menu's leading two groups whose titles are short enough for a third of the card; none when
    /// fewer than two are. A source whose page menu is a part of a longer list gives the drawer
    /// the longer list's bar with this (`TabsDataSource.drawerBar(for:)`).
    static func drawerBar(of groups: [[TabsKitMenuItem]]) -> [TabsKitMenuItem] {
        TabDrawerLayout.split(groups, title: \.title, id: \.id).quick
    }
}

/// Direction of a back/forward history list.
public enum TabsKitHistoryDirection: Hashable, Sendable {
    case back
    case forward
}

/// One entry of the back/forward long-press menu.
public struct TabsKitHistoryItem: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String

    public init(id: String, title: String, subtitle: String = "") {
        self.id = id
        self.title = title
        self.subtitle = subtitle
    }
}
