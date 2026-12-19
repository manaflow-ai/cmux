#if os(iOS)
import Observation
import SwiftUI
import UIKit

/// What a client implements to drive a `TabsView`. Make the conforming
/// class `@Observable`: the view re-renders from whatever it reads here.
///
/// Required: `tabs`, `activeTabID`, `newTabOptions`, `activate`, `close`,
/// `createTab` and `content(for:context:)`. Everything else has a default.
@MainActor
public protocol TabsDataSource: AnyObject, Observable {
    /// The live page of a tab.
    associatedtype Content: View
    /// A tab's card in the grid (and the neighbor page during a toolbar swipe).
    associatedtype Card: View = TabsKitThumbnailCard
    /// A row above the toolbar for the active tab (a composer, a key bar).
    associatedtype Accessory: View = EmptyView
    /// What covers the page while the address is being edited.
    associatedtype EditingBackground: View = TabsKitAddressSuggestions

    /// Tabs in grid order (new tabs go last, as in Safari).
    var tabs: [TabsKitTab] { get }
    /// The tab on screen; nil only when there are no tabs.
    var activeTabID: TabsKitTab.ID? { get }
    /// The (+) button's options. The first is the default kind. Empty while no tab can be made
    /// (no link to its backend, say): (+) stays where it is and a tap calls `newTabUnavailable()`.
    var newTabOptions: [TabsKitNewTabOption] { get }

    /// Makes `id` the active tab (a card tapped, a swipe, a suggestion).
    func activate(_ id: TabsKitTab.ID)
    /// Closes `id` and returns true once it is gone from `tabs` (when it
    /// was active, pick the next active tab). For Safari's timing take it
    /// out of `tabs` at once (the count changes and the grid reflows while
    /// a swiped card is still flying off) and confirm with your backend
    /// afterwards. Return false when the close was refused: put the tab
    /// back in `tabs`, its card springs back to its slot, and the kit shows
    /// your `notice` (set it to say why).
    func close(_ id: TabsKitTab.ID) async -> Bool
    /// Creates a tab, appends it to `tabs`, makes it active and returns its
    /// id; nil when it could not be created (the grid stays as it was).
    func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID?

    /// The live page, laid out at the full screen size (draw under the
    /// status bar, the toolbar and a side bar; `context.safeAreaInsets` says
    /// how much they cover, and controls stay inside it). The kit scales it
    /// into the zooming rect, so it must not depend on its on-screen size.
    @ViewBuilder func content(for tab: TabsKitTab, context: TabsKitContentContext) -> Content

    /// The tab's card, laid out at the full screen size like `content` and
    /// scaled down by the kit. The default shows `thumbnail(for:)`.
    @ViewBuilder func card(for tab: TabsKitTab) -> Card
    /// The card's content anchor: how far (page points) the card, and the
    /// live page as it zooms into a card, move the tab's content up, for a
    /// card that shows only the top `visibleHeight` points of the page
    /// (status bar included). A terminal returns what brings its prompt
    /// into view, so its card shows the screen you left, not its top rows.
    /// The zoom moves it with the scale (none full screen). Default 0.
    func cardContentOffset(for id: TabsKitTab.ID, visibleHeight: CGFloat) -> CGFloat
    /// How far (page points) the live page moves up as it zooms onto its card, and back as it
    /// leaves, at the card's size; the zoom moves it with its scale (none full screen). For a
    /// card that places its own content (a terminal's still ends just under its newest rows, and
    /// answers 0 to `cardContentOffset`): the page reaches the card's crop with the zoom instead
    /// of cutting to it in the frame the zoom lands. Asked for the zooming tab only, never for
    /// every card of the grid. The default is `cardContentOffset`, for a card the kit moves.
    func zoomContentOffset(for id: TabsKitTab.ID, visibleHeight: CGFloat) -> CGFloat
    /// A snapshot of the tab's page at full screen size for the default card.
    func thumbnail(for id: TabsKitTab.ID) -> UIImage?
    /// The tab grid is about to appear: refresh thumbnails now (once per
    /// opening; cards are not expected to update while the grid shows).
    func overviewWillAppear()
    /// A zoom from the grid heads to a page (true), or was turned back to the grid before it
    /// landed (false). Safari shows the live page again as it starts to grow: what a page holds
    /// still for the grid can be let go here, in the zoom's first frame. Default: nothing.
    func overviewLeavingChanged(_ leaving: Bool)
    /// The grid became visible (true) or was covered by a page (false):
    /// stop any card rendering while it is hidden. Default: nothing.
    func overviewVisibilityChanged(_ visible: Bool)
    /// The grid started (true) or stopped (false) scrolling: hold card
    /// updates until it stops, so none lands in a scroll frame.
    func overviewScrollingChanged(_ scrolling: Bool)
    /// The grid settled and is not scrolling (true), or a zoom, a scroll or
    /// the page took over (false): deferred card work (rendering a card's
    /// snapshot) runs only while this is true. Default: nothing.
    func overviewIdleChanged(_ idle: Bool)
    /// Select Tabs began (true) or ended (false): its controls and its title
    /// (the count) take the grid's whole top row, so show nothing of the
    /// host's there meanwhile: a header drawn over the grid, or a host bar's
    /// title and items (`TabsKitTheme.Metrics.hostBar`). The kit lays its row
    /// out by itself and cannot make room for what it does not draw. Called
    /// in the update that starts or ends the mode. Default: nothing.
    func overviewSelectingChanged(_ selecting: Bool)
    /// The grid settled with `id` active. Return true after making the
    /// tab's card show the live content's current frame (`thumbnail` or
    /// `card`) and pausing the live content (it keeps showing that frame):
    /// the kit then shows the static card and hides the live page until
    /// the grid is left (`resumeLiveContent`). Default false: the active
    /// card is the live page itself.
    func showStaticCard(for id: TabsKitTab.ID) -> Bool
    /// The grid is being left after `showStaticCard(for:)` returned true:
    /// the live content draws again (the zoom starts from its last frame,
    /// the same pixels as the card).
    func resumeLiveContent(_ id: TabsKitTab.ID)

    /// A row above the toolbar for the active tab, placed between the screen's side safe-area
    /// insets (`TabsKitContentContext.safeAreaInsets`). Default: none.
    @ViewBuilder func accessory(for tab: TabsKitTab, context: TabsKitContentContext) -> Accessory
    /// Shown over the page while the address field is focused. The default
    /// lists matching open tabs and a Search row.
    @ViewBuilder func editingBackground(_ editing: TabsKitAddressEditing) -> EditingBackground

    /// Back / forward (`TabsKitTabFeatures.history`).
    func goBack(_ id: TabsKitTab.ID)
    func goForward(_ id: TabsKitTab.ID)
    /// Top-left Back under a history-style prototype that keeps it for leaving the tab
    /// (`TabsKitHistoryStyle.backLeaves`). Default: `goBack`.
    func leave(_ id: TabsKitTab.ID)
    /// One step back in the page's own history (the prototypes' page controls). Default: `goBack`.
    func goBackInPage(_ id: TabsKitTab.ID)
    /// True when `history(_:for:)` returns lists: long-pressing back or
    /// forward then shows them in a menu.
    var providesHistoryMenus: Bool { get }
    /// The back or forward list, nearest entry first.
    func history(_ direction: TabsKitHistoryDirection, for id: TabsKitTab.ID) -> [TabsKitHistoryItem]
    func goToHistoryItem(_ item: TabsKitHistoryItem, in id: TabsKitTab.ID)
    /// The address field's Go key (`TabsKitTabFeatures.addressEditing`):
    /// a URL or a search.
    func navigate(_ id: TabsKitTab.ID, to text: String)
    /// Reload, or stop while loading (`TabsKitTabFeatures.reload`).
    func reloadOrStop(_ id: TabsKitTab.ID)
    /// The page menu's groups (`TabsKitTabFeatures.pageMenu`).
    func pageMenu(for tab: TabsKitTab) -> [[TabsKitMenuItem]]
    /// The tab's menu where it opens: the drawer out of its chip, or the page menu (beside the
    /// drawer or not). A row with `children` is a submenu in the page menu; the drawer lists its
    /// rows inline. Default: `pageMenu(for:)` in both places.
    func pageMenu(for tab: TabsKitTab, from surface: TabsKitMenuSurface) -> [[TabsKitMenuItem]]
    /// True when the page menu, opened while the tab's drawer is one tap away (the paged strip),
    /// opens that drawer instead: one menu with two ways in. Default false.
    func pageMenuOpensTabDrawer(for tab: TabsKitTab) -> Bool
    /// The buttons of the tab drawer's bar, under its header, when the source names them: they
    /// need not be rows of the page menu, and a row of it that is one of them is not shown twice.
    /// Nil (the default): the drawer makes them of the page menu's own first short titles
    /// (`TabsKitMenuItem.drawerBar(of:)`). Empty: no bar.
    func drawerBar(for tab: TabsKitTab) -> [TabsKitMenuItem]?
    /// The grid's More menu (the top-right ellipsis), when the host makes it: what the tabs belong
    /// to, when the host has actions for it (a window, a workspace). Non-empty, it is the whole
    /// menu: the kit adds no row of its own, and the host offers the kit's steps (New Tab, Select
    /// Tabs, Close All Tabs) by setting `TabsView`'s `overviewRequest`. Empty: the kit's own Close
    /// All Tabs. A section's `title` is its header (the workspace's name over short rows about it);
    /// a row with `children` opens as a submenu. Read when the menu's rows are, so keep it cheap. A
    /// host that draws the grid's More itself (a host bar, `TabsKitTheme.Metrics.hostBar`) shows the
    /// same sections with `TabsKitMenuRows`. Default: none.
    func overviewMenu() -> [TabsKitMenuSection]
    /// False while a tab's live content would show nothing yet (a terminal
    /// still attaching): the kit keeps the tab's card over it, so opening a
    /// card never flashes blank. Default true.
    func isContentReady(_ id: TabsKitTab.ID) -> Bool
    /// `id` just became the active tab: return true once to open its address field (a new browser
    /// tab opened ready to type, as Safari's is). Default false.
    func takeAddressEditingRequest(for id: TabsKitTab.ID) -> Bool
    /// A finger is on something that opens `id`: its card touched or lifted
    /// into its menu, or a toolbar swipe heading to it. Start what its live
    /// content needs (a terminal's attach) so it is ready when the tab shows.
    /// Called again for the same tab; keep it cheap and bounded. Default: nothing.
    func warmAhead(_ id: TabsKitTab.ID)
    /// `id` stopped being the tab on screen while its page may still be drawn beside it (a live
    /// neighbour of the paged strip): retake what its card shows, so the quick slide's frozen
    /// preview of it (`QuickSlidePreviewStore`) is the page as it was left. Cheap; off the main
    /// thread where it can be. Default: nothing.
    func refreshCardStill(for id: TabsKitTab.ID)
    /// Whether `id`'s page, while it is the tab on screen, can be copied from the screen for the
    /// quick slide's preview of it (`QuickSlidePreviewStore.captureActive`): true for a page that
    /// keeps changing and whose card is costly to build (a chat that streams), so its preview is
    /// never built again while the person reads it. False for a page the screen copy may miss (a
    /// terminal or a web view drawn by its own surface). Default false.
    func capturesLivePage(for id: TabsKitTab.ID) -> Bool
    /// The touch that warmed a card became a scroll of the overview: let go of
    /// what ``warmAhead(_:)`` started. Default: nothing.
    func letGoWarmAhead()
    /// Groups of items above Close Tab and Close Other Tabs in a card's
    /// long-press menu (Safari: Copy Link, Duplicate Tab). Default none.
    func cardMenu(for tab: TabsKitTab) -> [[TabsKitMenuItem]]
    /// Pinned tabs (Safari's pinned area above the grid): list them first in
    /// `tabs`. With `supportsPinning` the card menu offers Pin / Unpin Tab
    /// and Select Tabs offers Pin N Tabs.
    var pinnedTabIDs: Set<TabsKitTab.ID> { get }
    var supportsPinning: Bool { get }
    /// Pin or unpin tabs (move pinned ones to the front of `tabs`).
    func setPinned(_ ids: [TabsKitTab.ID], _ pinned: Bool)
    /// The links Select Tabs' Copy N Links puts on the pasteboard; empty
    /// hides the item.
    func links(for ids: [TabsKitTab.ID]) -> [URL]
    /// True when cards can be dragged to a new slot (long press, then move).
    var supportsReordering: Bool { get }
    /// A dragged card moved to `index` in `tabs`: reorder `tabs`.
    func moveTab(_ id: TabsKitTab.ID, to index: Int)
    /// A short message the kit shows as a glass toast at the top (a tab that
    /// could not be created, a step that failed). Set it when `createTab`
    /// returns nil so the user learns why; the grid stays as it was.
    var notice: String? { get }
    /// The toast was tapped away or timed out (5 s).
    func clearNotice()
    /// (+) was tapped (the strip's New Tab chip, the grid's (+)) while `newTabOptions` is empty:
    /// say why no tab can be made, and what happens next. (+) is never hidden for it. Default: nothing.
    func newTabUnavailable()
    /// The tabs the paged strip (`TabsKitToolbarStyle.pagedTabs`) shows while `id` is active, in
    /// order: every pane's tabs, pane by pane, each tab's `stripGroup` naming its pane (a divider
    /// stands between two panes). Default: all of `tabs`.
    func stripTabs(for id: TabsKitTab.ID) -> [TabsKitTab]
    /// Whether a sideways drag that starts at `touch` may swipe the page to the tab beside it
    /// (`devswitch.tabs.contentPaging`). The kit already leaves alone the leading edge (the back
    /// swipe's, `TabsKitTheme.Metrics.pageSwipeEdge`), the bar, text being edited, a press held
    /// before it moved, and a scroll view that can still scroll that way. Return false where the
    /// page keeps its own sideways drags the kit cannot see: a web page (its carousels, maps and
    /// sliders), a screen streamed from elsewhere, a key row. Default true.
    func allowsContentPaging(_ touch: TabsKitPagingTouch) -> Bool
    /// The bottom bar `tab`'s page draws itself, in `window`'s coordinates, when it has one (a
    /// terminal's composer dock; a tab's row above the toolbar, `accessory(for:context:)`, is its
    /// bar already). A sideways swipe on it pages on every tab kind, and the bar's tab controls
    /// (`BarNavigator`) sit on its top edge. Nil: none.
    func bottomBarFrame(for tab: TabsKitTab, in window: UIWindow?) -> CGRect?
    /// Whether the page of `id` can still zoom out (a web page zoomed in past its smallest zoom,
    /// `TabsKitPageZoom.canZoomOut`). Read when the fingers of a pinch come down: a page that can
    /// keeps the whole pinch (Safari's rule), so only a new pinch at its smallest zoom opens the
    /// grid. `TabsKitNavigationState.isZoomedIn` counts the same. Default false.
    func contentCanZoomOut(_ id: TabsKitTab.ID) -> Bool
}

extension TabsDataSource where Card == TabsKitThumbnailCard {
    public func card(for tab: TabsKitTab) -> TabsKitThumbnailCard {
        TabsKitThumbnailCard(tab: tab, image: thumbnail(for: tab.id))
    }
}

extension TabsDataSource where Accessory == EmptyView {
    public func accessory(for tab: TabsKitTab, context: TabsKitContentContext) -> EmptyView { EmptyView() }
}

extension TabsDataSource where EditingBackground == TabsKitAddressSuggestions {
    public func editingBackground(_ editing: TabsKitAddressEditing) -> TabsKitAddressSuggestions {
        TabsKitAddressSuggestions(editing)
    }
}

extension TabsDataSource {
    public func thumbnail(for id: TabsKitTab.ID) -> UIImage? { nil }
    public func cardContentOffset(for id: TabsKitTab.ID, visibleHeight: CGFloat) -> CGFloat { 0 }
    public func zoomContentOffset(for id: TabsKitTab.ID, visibleHeight: CGFloat) -> CGFloat {
        cardContentOffset(for: id, visibleHeight: visibleHeight)
    }
    public func overviewWillAppear() {}
    public func overviewLeavingChanged(_ leaving: Bool) {}
    public func overviewVisibilityChanged(_ visible: Bool) {}
    public func overviewScrollingChanged(_ scrolling: Bool) {}
    public func overviewIdleChanged(_ idle: Bool) {}
    public func overviewSelectingChanged(_ selecting: Bool) {}
    public func showStaticCard(for id: TabsKitTab.ID) -> Bool { false }
    public func resumeLiveContent(_ id: TabsKitTab.ID) {}
    public func goBack(_ id: TabsKitTab.ID) {}
    public func goForward(_ id: TabsKitTab.ID) {}
    public func leave(_ id: TabsKitTab.ID) { goBack(id) }
    public func goBackInPage(_ id: TabsKitTab.ID) { goBack(id) }
    public var providesHistoryMenus: Bool { false }
    public func history(_ direction: TabsKitHistoryDirection, for id: TabsKitTab.ID) -> [TabsKitHistoryItem] { [] }
    public func goToHistoryItem(_ item: TabsKitHistoryItem, in id: TabsKitTab.ID) {}
    public func navigate(_ id: TabsKitTab.ID, to text: String) {}
    public func reloadOrStop(_ id: TabsKitTab.ID) {}
    public func pageMenu(for tab: TabsKitTab) -> [[TabsKitMenuItem]] { [] }
    public func pageMenu(for tab: TabsKitTab, from surface: TabsKitMenuSurface) -> [[TabsKitMenuItem]] { pageMenu(for: tab) }
    public func pageMenuOpensTabDrawer(for tab: TabsKitTab) -> Bool { false }
    public func drawerBar(for tab: TabsKitTab) -> [TabsKitMenuItem]? { nil }
    public func overviewMenu() -> [TabsKitMenuSection] { [] }
    public func isContentReady(_ id: TabsKitTab.ID) -> Bool { true }
    public func takeAddressEditingRequest(for id: TabsKitTab.ID) -> Bool { false }
    public func warmAhead(_ id: TabsKitTab.ID) {}
    public func refreshCardStill(for id: TabsKitTab.ID) {}
    public func capturesLivePage(for id: TabsKitTab.ID) -> Bool { false }
    public func letGoWarmAhead() {}
    public func cardMenu(for tab: TabsKitTab) -> [[TabsKitMenuItem]] { [] }
    public var supportsReordering: Bool { false }
    public var pinnedTabIDs: Set<TabsKitTab.ID> { [] }
    public var supportsPinning: Bool { false }
    public func setPinned(_ ids: [TabsKitTab.ID], _ pinned: Bool) {}
    public func links(for ids: [TabsKitTab.ID]) -> [URL] { [] }
    public func moveTab(_ id: TabsKitTab.ID, to index: Int) {}
    public var notice: String? { nil }
    public func clearNotice() {}
    public func newTabUnavailable() {}
    public func stripTabs(for id: TabsKitTab.ID) -> [TabsKitTab] { tabs }
    public func allowsContentPaging(_ touch: TabsKitPagingTouch) -> Bool { true }
    public func bottomBarFrame(for tab: TabsKitTab, in window: UIWindow?) -> CGRect? { nil }
    public func contentCanZoomOut(_ id: TabsKitTab.ID) -> Bool { false }
}

/// A finger that may start a page swipe to the tab beside it (`TabsDataSource.allowsContentPaging`).
@MainActor
public struct TabsKitPagingTouch {
    /// The tab on screen.
    public var tab: TabsKitTab
    /// Where the finger went down, in the window's coordinates.
    public var location: CGPoint
    /// The window the finger is in.
    public weak var window: UIWindow?
    /// The view under the finger.
    public weak var view: UIView?
    /// The finger is on the tab's row above the toolbar (`accessory(for:context:)`, a web page's
    /// address row), not on its page.
    public var isOnAccessory: Bool
    /// The finger is on the tab's bottom bar: its row above the toolbar, or the bar its page draws
    /// itself (`TabsDataSource.bottomBarFrame`, a terminal's composer dock). A swipe there pages on
    /// every tab kind, as Safari's address bar swipes between tabs.
    public var isOnBottomBar: Bool

    public init(tab: TabsKitTab, location: CGPoint, window: UIWindow?, view: UIView?, isOnAccessory: Bool,
                isOnBottomBar: Bool? = nil) {
        self.tab = tab
        self.location = location
        self.window = window
        self.view = view
        self.isOnAccessory = isOnAccessory
        self.isOnBottomBar = isOnBottomBar ?? isOnAccessory
    }
}


extension EnvironmentValues {
    /// The page size a tab's card content is laid out at when the kit scales the full page into
    /// it: set on the grid's cards and on the zoom's and swipe's cards. Nil where a card is laid
    /// out at its own size (its long-press menu preview and its drag preview), so a card never
    /// takes its own size for the page's.
    @Entry public var tabsKitCardPageSize: CGSize? = nil
    /// A grid card's height over its width: the card shows its page from the top, `width x aspect`
    /// points of it. Safari's iPhone card (249.3 / 177, the top of a taller page) in a compact size
    /// class; the page's own aspect (all of it) in a regular width and height (`OverviewLayout`).
    @Entry public var tabsKitCardAspect: CGFloat = 249.3 / 177.0
    /// The card stands in for its page in the zoom (a card opened from the grid, until its live
    /// page lands): the kit moves it by `TabsDataSource.zoomContentOffset(for:visibleHeight:)`
    /// with the zoom's scale, so a card that places its own content on the grid draws its page
    /// from the page's top here and leaves the anchoring to the kit. False everywhere else.
    @Entry public var tabsKitCardAnchored: Bool = false
    /// With `tabsKitCardAnchored`: the zoom heads to the page (false once it is turned back to the
    /// grid). It changes when the zoom turns, not per frame. A card whose page hides part of what
    /// the card shows (rows under the top bar) hides it on the way to the page and shows it
    /// again on the way back, so neither landing swaps it in one frame.
    @Entry public var tabsKitCardOpening: Bool = true
    /// The card is drawn as the quick slide's frozen preview (`QuickSlidePreviewStore`): show the
    /// page's own last frame where there is one, as the page looked, rather than a stand-in.
    @Entry public var tabsKitFrozenPreview: Bool = false
}

/// Where and how a tab's live page is shown.
public struct TabsKitContentContext {
    /// The full screen size the content is laid out at.
    public var pageSize: CGSize
    /// Status bar (top) and toolbar (bottom) heights over the content, and the screen's own
    /// leading and trailing safe-area insets (iPhone Duo's vertical bar on one side; 0 on other
    /// iPhones). The content is laid out full screen with no safe area of its own: backgrounds
    /// may run under every edge, but controls and readable content stay inside all four, each
    /// side read on its own (never mirrored). Read it each layout; it changes with the display.
    public var safeAreaInsets: EdgeInsets
    /// The page is settled full screen and takes input (no zoom, swipe or menu).
    public var isInteractive: Bool
    /// The active tab's page (false: a live page beside it in the paged strip, `livePageTabs`).
    public var isActivePage: Bool = true
    /// A live page beside the active one while nothing slides it in: it is mounted and laid out,
    /// and no part of it is on screen. False for the active page, and for every page while a swipe
    /// or a strip tap moves the row. A page that streams (a chat) need not follow its content
    /// change by change while this is true; it catches up when it goes false. Always false while
    /// the developer switch `tabs.hiddenPause` is off, its default.
    public var isOffScreen: Bool = false
    /// A quick slide is over the page (the dock, the drawer, a scrub or fling of the strip, a
    /// landing), not only a finger on the edge rail: the person is looking at the slide.
    public var isQuickSliding: Bool = false
    /// A pinch is driving the tab zoom: stop the content's own pinch zoom
    /// (for a web view, disable its pinch recognizer while this is true).
    public var isZoomGestureActive: Bool
    /// The toolbar is collapsed into the pill.
    public var isToolbarCollapsed: Bool
    /// The top bar shows the paged strip of tabs (`TabsKitToolbarStyle.pagedTabs`) instead of
    /// the address capsule: a page with an address puts its own search field at the bottom.
    public var showsTabStrip: Bool = false
    /// The page menu is open: a page's own page-menu and reload buttons dim, as the bar's do.
    public var isPageMenuOpen: Bool = false
    let onScroll: @MainActor (CGFloat) -> Void
    var onBeginAddressEditing: @MainActor () -> Void = {}
    var onOpenPageMenu: @MainActor (CGRect) -> Void = { _ in }

    /// The tabs screen's coordinate space: measure an `openPageMenu(from:)` anchor in it.
    public static var coordinateSpace: NamedCoordinateSpace { .named(TabsScreenSpace.name) }

    /// Opens the address field (the active tab's URL, its suggestions and other tabs), as a tap
    /// on the address capsule does: the strip's bottom search field calls it.
    @MainActor public func beginAddressEditing() { onBeginAddressEditing() }

    /// Opens the active tab's page menu out of `anchor`, a capsule near the bottom edge measured
    /// in `coordinateSpace`: the menu grows up from it, as the old bottom bar's grew from its
    /// capsule. The strip's bottom address row calls it (the strip leaves the top bar no capsule).
    @MainActor public func openPageMenu(from anchor: CGRect) { onOpenPageMenu(anchor) }

    init(pageSize: CGSize, safeAreaInsets: EdgeInsets, isInteractive: Bool, isZoomGestureActive: Bool, isToolbarCollapsed: Bool,
         onScroll: @escaping @MainActor (CGFloat) -> Void) {
        self.pageSize = pageSize
        self.safeAreaInsets = safeAreaInsets
        self.isInteractive = isInteractive
        self.isZoomGestureActive = isZoomGestureActive
        self.isToolbarCollapsed = isToolbarCollapsed
        self.onScroll = onScroll
    }

    /// Report the user's finger travel on the content (points; positive =
    /// finger moving down, revealing content above). About 15 pt up collapses
    /// the toolbar and 6 pt down expands it, as in Safari.
    @MainActor public func reportScroll(fingerDelta: CGFloat) {
        onScroll(fingerDelta)
    }
}

extension View {
    /// Collapses and expands the toolbar from a SwiftUI scroll view's
    /// content offset. Apply it to the `ScrollView` in your tab content.
    public func tabsKitReportsScroll(_ context: TabsKitContentContext) -> some View {
        onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { old, new in
            context.reportScroll(fingerDelta: old - new)
        }
    }
}

/// The address field's state, for `editingBackground`.
public struct TabsKitAddressEditing {
    /// What is typed so far.
    public var query: String
    /// The tab being edited (nil while there is none).
    public var tab: TabsKitTab?
    /// All open tabs (for "Switch to Tab").
    public var tabs: [TabsKitTab]
    /// Status bar height: start the list below it.
    public var safeTop: CGFloat
    /// The screen's leading and trailing safe-area insets (0 on iPhones without a side bar):
    /// keep the list's rows between them.
    public var safeLeading: CGFloat = 0
    public var safeTrailing: CGFloat = 0
    let onGo: @MainActor (String) -> Void
    let onSwitch: @MainActor (TabsKitTab.ID) -> Void

    init(query: String, tab: TabsKitTab?, tabs: [TabsKitTab], safeTop: CGFloat, safeLeading: CGFloat = 0,
         safeTrailing: CGFloat = 0,
         onGo: @escaping @MainActor (String) -> Void, onSwitch: @escaping @MainActor (TabsKitTab.ID) -> Void) {
        self.query = query
        self.tab = tab
        self.tabs = tabs
        self.safeTop = safeTop
        self.safeLeading = safeLeading
        self.safeTrailing = safeTrailing
        self.onGo = onGo
        self.onSwitch = onSwitch
    }

    /// Navigates the edited tab to `text` and ends editing.
    @MainActor public func go(_ text: String) { onGo(text) }
    /// Switches to another tab and ends editing.
    @MainActor public func switchToTab(_ id: TabsKitTab.ID) { onSwitch(id) }
}

/// The default card: the tab's thumbnail at full screen size (top aligned),
/// or its symbol on the page background before there is one.
public struct TabsKitThumbnailCard: View {
    var tab: TabsKitTab
    var image: UIImage?
    @Environment(\.tabsKitTheme) private var theme

    public init(tab: TabsKitTab, image: UIImage?) {
        self.tab = tab
        self.image = image
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                theme.colors.pageBackground
                if let image {
                    Image(uiImage: image).resizable().interpolation(.medium)
                        .frame(width: geo.size.width, height: geo.size.width * image.size.height / max(1, image.size.width))
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                        .clipped()
                } else {
                    Image(tabsSymbol: tab.systemImage)
                        .font(.system(size: 72, weight: .light))
                        .foregroundStyle(theme.colors.secondaryLabel)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}
#endif
