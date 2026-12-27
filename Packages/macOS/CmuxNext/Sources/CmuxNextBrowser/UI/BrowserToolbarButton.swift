public import CmuxNextCompat
public import CmuxNextIcons
import Foundation

/// The buttons at the trailing end of the browser toolbar, in order, after
/// the pinned extensions (cx-6qwm): the media hub while a
/// tab plays media, the zoom level while
/// the page is not at 100 %, Favorites, Downloads once this session has
/// downloaded something, then the classic browser pane's
/// design mode, theme and DevTools, the tab's browser profile, and More. Each press runs one
/// catalog action (`BrowserToolbarHandlers` in the App), so the palette,
/// the CLI, the socket and the menus share it.
///
/// A pinned button always shows (cx-d0d.81, `browser.toolbarButtons`, the Settings switches): Leo
/// 2026-12-07, "these buttons dont seem to work", "the functional buttons/displays of the buttons
/// are not there", because a switched-on media hub, zoom or Downloads showed only while it had
/// something to show. Now a switch that is on puts the button there, idle or not (the media hub
/// says Nothing Playing, Downloads No Downloads). Unpinned, the media hub and Downloads still show
/// while they have something (as Chrome's), and zoom is never a switch: it shows while the page is
/// zoomed (as Edge's and Chrome's). Design mode (the omnibar's pointer) and the page theme (a More
/// menu row) are not toolbar buttons any more (Leo: "it's also a bit weird to have some of those
/// options actually"). By default only the profile is pinned, so a page shows Back, Forward,
/// Reload, the address bar, its profile and More.
/// The rest are rows of the More menu, whose Show in Toolbar items pin them.
public nonisolated enum BrowserToolbarButton: String, CaseIterable, Hashable, Sendable {
    /// The media hub (`browser.media.show`): what every tab plays, with
    /// its controls. Shown while a tab has media, as in Edge.
    case media
    /// The page's zoom level; a press returns to Actual Size. Shown only
    /// while the page is zoomed, as Edge's address bar does.
    case zoom
    case favorites
    /// The downloads menu (`browser.downloads.show`). Shown once the tab
    /// started a download in this run, or while any download runs, as
    /// Chrome's toolbar does; never for downloads kept from an earlier run.
    case downloads
    case designMode
    case theme
    case devTools
    /// The tab's browser profile, as its avatar: the last button before More, outside the address
    /// bar (Leo 2026-11-22, "move it outside the omnibar like a normal ... browser ... have their
    /// profiles on the right"; cmuxterm-hq RFD 0050, D1). A press opens the profile menu.
    case profile
    case overflow

    /// A press opens a menu or popover (media, Downloads, profile, theme,
    /// More), so a right-click presses it too (cx-2lm4). Zoom resets and
    /// the toggles toggle, so a right-click leaves them alone.
    public var opensMenu: Bool {
        switch self {
        case .media, .downloads, .profile, .theme, .overflow: true
        case .zoom, .favorites, .designMode, .devTools: false
        }
    }

    /// The press opens the menu, and the held press's drag and release pick a row in it, as on a
    /// pop-up button's `NSMenu` (Leo: "so he click and hold on the context menu start and then it
    /// goes over and then release should go"). Downloads opens a popup, not a menu, which does not
    /// follow a held press, so it keeps opening on the release.
    public var followsPress: Bool { opensMenu && self != .downloads }

    /// Accessibility identifier (UI automation, `debug.extensions.toolbar`).
    public var identifier: String { "browser.toolbar.\(rawValue)" }

    /// The catalog action a press runs (`BrowserToolbarHandlers.actionID(for:)` in the App). The theme button runs
    /// `browserTheme` from its menu, one item per scheme.
    public var actionName: String {
        switch self {
        case .media: "browser.media.show"
        case .zoom: "browserZoomReset"
        case .favorites: "bookmark.manager"
        case .downloads: "browser.downloads.show"
        case .designMode: "toggleBrowserDesignMode"
        case .profile: "browser.profile.choose"
        case .theme: "browserTheme"
        case .devTools: "toggleBrowserDeveloperTools"
        case .overflow: "browser.overflow.menu"
        }
    }

    /// How early the button hides as the pane narrows (`BrowserToolbarButtonsView.collapse`), unpinned:
    /// design mode and DevTools at level 1, the rest at level 2; More always
    /// stays and lists the hidden ones. A pinned button hides only at ``pinnedCollapseLevel``.
    public var collapseLevel: Int? {
        switch self {
        case .designMode, .devTools: 1
        case .media, .zoom, .favorites, .downloads, .profile, .theme: 2
        case .overflow: nil
        }
    }

    /// The level at which a pinned button folds into More, the toolbar's last: a pin is a person's
    /// explicit choice, so it is the last thing to go as the pane narrows. Before, every button but
    /// More hid at level 2, pinned or not (Leo saw his switched-on buttons disappear in a narrow pane
    /// and took it for a broken setting; on keeping pins longest: "idk maybe? im not sure if we really
    /// care that much about this behaviour... you can argue for it if you want/").
    public static let pinnedCollapseLevel = 3

    /// The deepest collapse level: every button but More hidden.
    public static let maxCollapseLevel = pinnedCollapseLevel

    /// Whether the button is hidden at collapse `level`, `pinned` or not.
    public func isCollapsed(at level: Int, pinned: Bool = false) -> Bool {
        guard let unpinned = collapseLevel else { return false }
        return (pinned ? Self.pinnedCollapseLevel : unpinned) <= level
    }

    /// Whether a person can pin or unpin it (a Settings switch, a Show in Toolbar row): the media
    /// hub, Favorites, Downloads, the profile and DevTools. More always shows; zoom shows by itself;
    /// design mode and the theme are not toolbar buttons.
    public var isPinnable: Bool {
        switch self {
        case .media, .favorites, .downloads, .profile, .devTools: true
        case .zoom, .designMode, .theme, .overflow: false
        }
    }

    /// The buttons a person can pin, in toolbar order.
    public static var pinnable: [BrowserToolbarButton] { allCases.filter(\.isPinnable) }

    /// Whether the button shows by itself, unpinned, while it has something to show
    /// (``hasContent(_:)``): the media hub, zoom and Downloads.
    public var showsByItself: Bool {
        switch self {
        case .media, .zoom, .downloads: true
        case .favorites, .designMode, .theme, .devTools, .profile, .overflow: false
        }
    }

    /// Whether the button has something to show: the media hub only while a
    /// tab has media, zoom only while the page is zoomed, Downloads only once
    /// the tab downloaded something or while a download runs.
    public func hasContent(_ facts: BrowserToolbarFacts) -> Bool {
        switch self {
        case .media: facts.media.sessions > 0
        case .zoom: BrowserZoom.percent(facts.zoom) != 100
        case .downloads: facts.downloads.count > 0 || facts.downloads.inProgress
        default: true
        }
    }

    /// Whether the button shows at collapse `level`: More always, a pinned button until level 3
    /// (idle or not), and, until its own level, an unpinned media hub, zoom or Downloads while it has
    /// something to show.
    public func isShown(at level: Int, _ facts: BrowserToolbarFacts, pinned: Set<BrowserToolbarButton>) -> Bool {
        if self == .overflow { return true }
        let isPinned = isPinnable && pinned.contains(self)
        guard !isCollapsed(at: level, pinned: isPinned) else { return false }
        if isPinned { return true }
        return showsByItself && hasContent(facts)
    }

    /// The Show in Toolbar item's title.
    public var pinTitle: String {
        switch self {
        case .media: Strings.toolbarMedia
        case .zoom: Strings.toolbarPinZoom
        case .favorites: Strings.toolbarFavorites
        case .downloads: Strings.toolbarDownloads
        case .designMode: Strings.toolbarDesignMode
        case .theme: Strings.toolbarPinTheme
        case .devTools: Strings.toolbarPinDevTools
        case .profile: Strings.toolbarProfileUnknown
        case .overflow: Strings.toolbarMore
        }
    }

    /// The More menu's Show in Toolbar submenu title.
    public static var showInToolbarTitle: String { Strings.toolbarShowInToolbar }
    /// The More menu's zoom row title (before its −, percent, + and reset).
    static var zoomRowTitle: String { Strings.toolbarMenuZoom }
}

/// What one toolbar button shows.
public nonisolated struct BrowserToolbarButtonState: Hashable, Sendable {
    public var icon: IconName
    /// Tooltip and accessibility label; the reason when disabled.
    public var label: String
    public var isEnabled: Bool
    /// Drawn in the accent color (design mode on, DevTools open).
    public var isActive: Bool
    /// Hover shows `label` as a tooltip (`BrowserToolbarPolicy.toolTipInforms`).
    public var showsToolTip = true
    /// A progress ring around the icon (Downloads while one runs): 0...1, or
    /// a negative value for a running download of unknown size; nil draws none.
    public var progress: Double?

    public init(icon: IconName, label: String, isEnabled: Bool = true, isActive: Bool = false) {
        self.icon = icon
        self.label = label
        self.isEnabled = isEnabled
        self.isActive = isActive
    }
}

/// Facts about the tab that decide the buttons' states.
public nonisolated struct BrowserToolbarFacts: Hashable, Sendable {
    public var engine: BrowserEngineKind
    /// A live page whose engine hosts DevTools (a running Chromium tab), or
    /// WebKit's inspector.
    public var hostsDevTools: Bool
    public var devToolsOpen: Bool
    public var designMode: Bool
    public var colorScheme: BrowserColorScheme
    /// The tab's browser profile name, when known.
    public var profileName: String?
    /// The page's zoom factor, 1.0 = 100 %.
    public var zoom: Double
    /// The tab's downloads of this run (`count`) and whether any download runs.
    public var downloads: BrowserToolbarDownloads
    /// Media in every tab.
    public var media: BrowserToolbarMedia

    public init(engine: BrowserEngineKind, hostsDevTools: Bool, devToolsOpen: Bool = false, designMode: Bool = false,
                colorScheme: BrowserColorScheme = .system, profileName: String? = nil, zoom: Double = 1,
                downloads: BrowserToolbarDownloads = BrowserToolbarDownloads(), media: BrowserToolbarMedia = BrowserToolbarMedia()) {
        self.engine = engine
        self.hostsDevTools = hostsDevTools
        self.devToolsOpen = devToolsOpen
        self.designMode = designMode
        self.colorScheme = colorScheme
        self.profileName = profileName
        self.zoom = zoom
        self.downloads = downloads
        self.media = media
    }
}

