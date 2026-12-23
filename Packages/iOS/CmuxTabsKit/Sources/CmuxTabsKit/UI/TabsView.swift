#if os(iOS)
import Combine
import SwiftUI
import UIKit

/// A Mobile Safari style tab experience for any content: the live page edge
/// to edge under a floating glass toolbar (collapsing pill, address
/// editing, page menu, back | forward, swipe between tabs), and a two-column
/// tab grid reached by the tabs button or a pinch, with the page zooming
/// into its card on one interruptible spring.
///
/// Give it a `TabsDataSource`; put it full screen (it ignores the safe
/// area and keyboard and lays out the toolbar itself).
public struct TabsView<Source: TabsDataSource>: View {
    let source: Source
    let isShowingOverview: Binding<Bool>?
    let overviewRequest: Binding<TabsKitOverviewRequest?>?
    @Environment(\.tabsKitTheme) private var theme
    /// UIKit's room for the window's top-leading corner (`onLeadingCornerRoomChange`); nil until read.
    @State private var cornerRoom: CGFloat?
    /// The top inset for the host bar's row (`TabsKitTheme.Metrics.hostBar`). On iPhone it starts at
    /// the window's status bar inset, read as the view is made (`WindowTopInsetProbe.seed`): left nil
    /// until the probe's first report, a pushed page's first layout passes took the safe area's top,
    /// which includes the navigation bar, as the page's top, and its content moved up 54 pt a few
    /// frames into the push. Inside the push's animation that drew the new-chat prompt sliding 27 pt
    /// down and snapping back up as the push ended (Aziz, 2026-12-15). On iPad it stays nil until read.
    @State private var windowTop: CGFloat? = WindowTopInsetProbe.seed()
    /// The window's own bottom inset, for a host that owns the bottom edge
    /// (`TabsKitTheme.Metrics.ownsBottomEdge`): read as the view is made, then from the probe.
    @State private var windowBottom: CGFloat? = WindowTopInsetProbe.seedBottom()
    /// The keyboard as it was before a back swipe that carries the screen away (`KeyboardPopCarry`).
    @State private var popCarry = KeyboardPopCarry()

    /// `isShowingOverview`: optional two-way binding to the tab grid. Set it
    /// to open or close the grid with the same zoom as the tabs button; the
    /// kit sets it when the user opens or closes the grid.
    /// `overviewRequest`: a host that makes the grid's More (`TabsDataSource.overviewMenu()`) sets it
    /// to ask for the kit's own steps there (New Tab, Select Tabs, Close All Tabs); the kit takes
    /// each as from its own control and sets it back to nil.
    public init(source: Source, isShowingOverview: Binding<Bool>? = nil, overviewRequest: Binding<TabsKitOverviewRequest?>? = nil) {
        self.source = source
        self.isShowingOverview = isShowingOverview
        self.overviewRequest = overviewRequest
    }

    public var body: some View {
        // The outermost reader respects the keyboard: SwiftUI changes its
        // bottom inset inside the keyboard's own animation, so the address
        // field rides exactly with the keyboard (no notification lag).
        GeometryReader { withKeyboard in
            GeometryReader { outer in
                GeometryReader { full in
                    let kb = withKeyboard.safeAreaInsets.bottom
                    // Each side's inset is read on its own (iPhone Duo's vertical bar sits on one
                    // side only); the page, the bar and the grid keep their controls between them.
                    // Under a host bar the safe area's top is the bar's bottom; the kit's row is in
                    // the bar's row, measured in this column on iPad and from the status bar on iPhone.
                    let hostBarTop = theme.metrics.hostBar && theme.metrics.barEdge == .top ? windowTop : nil
                    // A host that hides the bars under the kit: the window's bottom inset, never more.
                    let safeBottom = theme.metrics.ownsBottomEdge
                        ? windowBottom.map { min($0, outer.safeAreaInsets.bottom) } ?? outer.safeAreaInsets.bottom
                        : outer.safeAreaInsets.bottom
                    TabsScreen(source: source, isShowingOverview: isShowingOverview, overviewRequest: overviewRequest, size: full.size,
                               safeTop: hostBarTop.map { min($0, outer.safeAreaInsets.top) } ?? outer.safeAreaInsets.top,
                               hostBarBottom: hostBarTop == nil ? 0 : outer.safeAreaInsets.top,
                               safeBottom: safeBottom,
                               safeLeading: outer.safeAreaInsets.leading, safeTrailing: outer.safeAreaInsets.trailing,
                               // Through a back swipe that carries the screen away, the keyboard as it was
                               // before (`KeyboardPopCarry`).
                               keyboard: popCarry.keyboard(inset: kb > outer.safeAreaInsets.bottom + 1 ? kb : 0))
                        // The window controls' corner on iPad: the top
                        // row starts past it, as a navigation bar's leading items do. A corner the
                        // side inset already clears (iPhone Duo's rounded screen corner) moves nothing.
                        .environment(\.tabsKitLeadingCorner,
                                     theme.metrics.cornerToClear(cmuxTabsTopLeadingCorner(full), room: cornerRoom))
                        .onLeadingCornerRoomChange { cornerRoom = $0 }
                        .onToolbarTopInsetChange(metrics: theme.metrics) { top in
                            if theme.metrics.hostBar { windowTop = top }
                        } bottom: { bottom in
                            if theme.metrics.ownsBottomEdge { windowBottom = bottom }
                        }
                }
                .ignoresSafeArea()
            }
            .ignoresSafeArea(.keyboard)
        }
        .background { KeyboardPopCarry.Probe(carry: popCarry).ignoresSafeArea() }
    }
}

struct TabsScreen<Source: TabsDataSource>: View {
    /// Where page history lives (`TabsKitHistoryStyle`): the shipped dock, or a DEBUG pick.
    @AppStorage(TabsKitHistoryStyle.defaultsKey) private var historyStyleName = ""
    private var historyStyle: TabsKitHistoryStyle {
        #if DEBUG
        TabsKitHistoryStyle.named(historyStyleName)
        #else
        TabsKitHistoryStyle.shipped
        #endif
    }
    let source: Source
    let isShowingOverview: Binding<Bool>?
    let overviewRequest: Binding<TabsKitOverviewRequest?>?
    let size: CGSize
    let safeTop: CGFloat
    /// The bottom of the host's navigation bar (`TabsKitTheme.Metrics.hostBar`): the safe area's
    /// top under it. 0 without a host bar. Read live: the page and the grid share the one bar, so
    /// a rotation on the page is already in it when the grid opens.
    var hostBarBottom: CGFloat = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// A regular width and height: grid cards take the page's aspect (`OverviewLayout.wholePageCards`).
    private var wholePageCards: Bool { horizontalSizeClass == .regular && verticalSizeClass == .regular }
    let safeBottom: CGFloat
    /// The screen's side safe-area insets, each its own (0 on iPhones without a side bar).
    let safeLeading: CGFloat
    let safeTrailing: CGFloat
    /// Software keyboard height from the screen bottom (0 when hidden).
    let keyboard: CGFloat

    @State private var chrome = ChromeState()
    /// Bumped when the strip must go back to the active chip by itself (a New Tab that failed).
    @State private var stripRestToken = 0
    /// Bumped to open the active chip's drawer as a tap on it does: the page menu's ≡ when the
    /// source makes it a second way into the drawer (`TabsDataSource.pageMenuOpensTabDrawer`).
    @State private var stripDrawerToken = 0
    /// A tapped chip the page is sliding to.
    @State private var stripTapTarget: Int?
    /// The dock has opened (`dockWakeDelay`): the pages beside the one on screen take in what they
    /// skipped (`TabsKitContentContext.isOffScreen`) after the frame that opened the dock, which
    /// already copies the screen and lays the dock out.
    @State private var dockPagesAwake = false
    private static var dockWakeDelay: Duration { .milliseconds(300) }
    /// The strip's finger is moving the page (`stripMoved`), until the release it ends with
    /// (`stripReleased`), or the strip going before it (`endStranded`).
    @State private var stripDragging = false
    /// The quick slide's gesture in flight (`TabsKitQuickSlide`).
    @State private var quickSlide = QuickSlideState()
    /// The dock's frozen previews of the active pane's tabs, kept warm (`QuickSlidePreviewStore`).
    @State private var quickPreviews = QuickSlidePreviewStore()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.tabsKitLeadingCorner) private var leadingCorner
    /// The strip rests on the New Tab chip: the active tab stays on screen as it was, under the
    /// chip's menu (Aziz, 2026-12-02: "I prefer it to preserve the current tab").
    @State private var parkedOnNewTab = false
    /// The tab on screen when the strip parked on the New Tab chip. The strip shows the chip only
    /// while that tab is still active: the tab a pick makes takes the strip in the same update as
    /// its chip is inserted, so the row never jumps to the chip's new place and back (I24).
    @State private var parkedOver: TabsKitTab.ID?
    /// The New Tab chip's menu is open.
    @State private var newTabMenuOpen = false
    /// A kind was picked in the menu while this tab was on screen: the tab it makes slides in
    /// from the right once it is active.
    @State private var newTabPickedFrom: TabsKitTab.ID?
    /// The view identity of the active tab as last seen (`TabSwitchKeyboard.takesOverViews`).
    @State private var activeViewID: TabsKitTab.ID?
    /// `TabsKitDevSwitch`: live pages beside the one on screen, and the New Tab chip's menu.
    @AppStorage(TabsKitDevSwitch.liveNeighborsKey) private var liveNeighborsSwitch = TabsKitDevSwitch.on
    /// How many of the pages beside the active one are mounted while the strip rests
    /// (`StripNeighbourWake`): none in the open's first frames, both once it has settled.
    @State private var neighbourSides = 0
    @AppStorage(TabsKitDevSwitch.newTabMenuKey) private var newTabMenuSwitch = TabsKitDevSwitch.on
    /// `TabsKitDevSwitch`: a sideways swipe on the page itself moves to the tab beside it (`ContentPaging`).
    @AppStorage(TabsKitDevSwitch.contentPagingKey) private var contentPagingSwitch = TabsKitDevSwitch.on
    /// The page swipe's bookkeeping (`ContentPagingBox`): read by its gesture, never drawn from.
    @State private var paging = ContentPagingBox()
    @Environment(\.layoutDirection) private var layoutDirection
    /// Close All Tabs is waiting for the person's answer.
    @State private var confirmingCloseAll: CloseAllConfirmation?
    /// The page <-> grid transition (one interruptible progress value).
    @State private var zoomDriver = TabZoomDriver()
    /// The active tab's live pages and every part of them the zoom moves, on the render server.
    @State private var pageStage = PageStage()
    /// Swipe-to-close offsets of the grid's cards.
    @State private var cardSwipes = CardSwipeState()
    /// What the grid's cards and controls do, set again on every run of this body: the grid keeps
    /// forwarding closures into it, so it need not run again to have this run's (`TabOverview.==`).
    /// Held weakly here (`OverviewActionsRef`): the grid's view owns the box, and the box's closures
    /// hold this screen, so the screen's own state holding it was a cycle that a run after the
    /// disappear (a pop on its way, a change while a page covers the screen) made for good.
    @State private var overviewActions = OverviewActionsRef()
    /// Tab the zoom shows: the active tab, a tapped card, or a created tab.
    @State private var zoomTabId: String?
    /// The grid's scroll offset and content origin, written on every scroll
    /// frame. A reference (not `@State` values) so a scroll frame does not
    /// re-evaluate this screen and every card; only the views that read it
    /// (the zoom while it runs, the live page following its card) update.
    @State private var gridScroll = GridScrollTracker()
    private var gridContentOrigin: CGPoint? { gridScroll.screenOrigin }
    private var overviewScroll: CGFloat { gridScroll.offset }
    /// The active tab shown on the settled grid by its static card
    /// (`TabsDataSource.showStaticCard(for:)`).
    @State private var staticCardID: String?
    /// (+) pressed and the tab not created yet: the grid shows a placeholder
    /// card until the source lists the new tab (NewTabSlot).
    @State private var pendingNewTab: TabsKitNewTabOption?
    @State private var newTabSlot: NewTabSlot?
    /// A just-created tab opening from the screen's centre (Safari's new
    /// tab, not from its grid slot), and how.
    @State private var newTabZoomID: String?
    @State private var newTabZoom = NewTabZoom.plus
    /// A card tapped while the zoom headed to the grid: opened once it settles (when it could not
    /// open at once: `openWhileArriving`).
    @State private var queuedOpen: String?
    /// The page whose flight to the grid a tapped card cut short (`TabZoomDriver.departing`): which
    /// tab, and a still of it as it was on screen then.
    @State private var departingFlight = DepartingFlight()
    /// A card opened from the grid whose live page was not mounted (any card but the active
    /// tab's): its frozen card is what zooms, as Safari grows a tab's snapshot, and the live pages
    /// swap once the zoom has landed (`LandingPage`).
    @State private var landingPage = LandingPage()
    /// The active tab changed on the settled grid (its tab was closed): its
    /// grid card stands for it until the grid is left, so the live page
    /// never appears in the closed card's slot next to that card.
    @State private var activeChangedOnGrid = false
    /// The card a long press owns (lifted for its menu, or being dragged).
    @State private var pressedCard: String?
    /// The grid is in Select Tabs (`TabOverview`).
    @State private var selectingTabs = false
    /// On the settled grid the active card is drawn by the grid, not by the
    /// live page above it, whenever the grid must stack or animate it with
    /// the others: its tab changed, it is long-pressed, a card is being
    /// swiped (the flung card passed under the live page of its neighbour),
    /// or it is being closed (its removal fades and shrinks the card).
    /// In Select Tabs too: the live page is drawn over the whole grid, so it
    /// covered the open tab's mark, kept its close button there, and hid what
    /// the grid drew near it; as a card of the grid the open tab is marked and
    /// toggled like every other.
    private var gridDrawsActive: Bool {
        // The iPad detail can extend beneath the sidebar. Once the zoom lands,
        // use the grid's preview and selection badge for every card. A scaled
        // live chat lays out at window width and clips its leading text.
        UIDevice.current.userInterfaceIdiom == .pad || activeChangedOnGrid
            || (pressedCard != nil && pressedCard == activeID) || !cardSwipes.raisedCards.isEmpty || selectingTabs
    }
    /// The pinch that drives the zoom (page -> grid, card -> page, or grabbing a running zoom).
    @State private var pinchSession = ZoomPinchSession()
    @State private var zoomPinchActive = false
    /// The swipe up on the bar that drives the zoom, with its travel fixed
    /// when it started (nil when no bar swipe drives it).
    @State private var barSwipe: BarSwipe.Tracking?
    @Environment(\.scenePhase) private var scenePhase
    /// The insets the grid last had on screen: a page that hides a tab bar or
    /// the status bar has smaller ones, and a card revealed or laid out
    /// against them landed under the grid's bar once they came back
    /// (cmux-next real host, Back to Terminals: 63 pt short).
    @State private var gridTop: CGFloat = 0
    @State private var gridBottom: CGFloat = 0
    private var gridSafeTop: CGFloat { max(safeTop, gridTop) }
    private var gridSafeBottom: CGFloat { max(safeBottom, gridBottom) }
    /// The grid's scroll position. A point is the layout's offset (0 at the top): the scroll view
    /// measures it from below its insets, the bars' bands (`OverviewLayout.topEdgeBand`), not as
    /// its raw content offset.
    @State private var overviewPosition = ScrollPosition(edge: .top)
    @State private var menuExpanded = false
    @State private var menuContent = false
    /// The page menu's rows, built when the menu opens (CMUX-15). Built in `body`, every
    /// change the rows read (an agent chat's turns as it streams, its running state, the
    /// layout) re-ran this whole view and rebuilt the hidden menu, so the page stuttered
    /// and the menu opened late while an agent worked. A menu shows what was true when
    /// it opened, as UIKit's do.
    @State private var menuGroups: [[TabsKitMenuItem]] = []
    /// The open drawer's bar, when the source names it.
    @State private var drawerBar: [TabsKitMenuItem]?
    /// The capsule a page's own row opened the page menu from (`TabsKitContentContext.openPageMenu`):
    /// the menu grows up from it. Nil: the bar's capsule.
    @State private var menuAnchor: CGRect?
    /// The active chip's capsule the tab drawer opened from (`TabDrawer`); nil: no drawer.
    @State private var drawerChip: CGRect?
    @Environment(\.tabsKitTheme) private var theme

    private var fullRect: CGRect { CGRect(origin: .zero, size: size) }
    /// The page's leading points an opaque column covers (`TabsKitMetrics.leadingInsetCovered`, with
    /// regular-width cards): the zoom and the dock's landing run from the page past them.
    private var coveredLeading: CGFloat { wholePageCards && theme.metrics.leadingInsetCovered ? safeLeading : 0 }
    private var tabs: [TabsKitTab] { source.tabs }
    private var activeID: String? { source.activeTabID }
    private var activeTab: TabsKitTab? { activeID.flatMap { id in tabs.first { $0.id == id } } }
    private var activeIndex: Int? { activeID.flatMap { id in tabs.firstIndex { $0.id == id } } }

    /// The zoom between its frames (`ZoomCourse`). This body never reads the zoom's frame (its
    /// progress): the views that draw it do (`ZoomFrameReader`), so a frame of the zoom runs them
    /// and not this screen. Gesture handlers read `zoomDriver.state`.
    private var zoomState: ZoomCourse { zoomDriver.course }
    /// The grid is on screen (settled, opening, closing or pinched).
    private var overviewVisible: Bool { zoomState.showsOverview }
    /// Card titles and close buttons appear over the last fifth of the way.

    /// Leading tabs the source has pinned (they sit in the pinned area).
    private var pinnedCount: Int {
        let pins = source.pinnedTabIDs
        return pins.isEmpty ? 0 : (tabs.firstIndex { !pins.contains($0.id) } ?? tabs.count)
    }

    private var overviewLayout: OverviewLayout {
        OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: newTabSlot?.cardCount(in: tabs.map(\.id)) ?? tabs.count,
                       pinned: pinnedCount, safeLeading: safeLeading, safeTrailing: safeTrailing, wholePageCards: wholePageCards,
                       coveredLeading: coveredLeading, barBottom: hostBarBottom, adaptiveColumns: UIDevice.current.userInterfaceIdiom == .pad)
    }

    private var toolbarLayout: ToolbarLayout {
        ToolbarLayout.make(metrics: theme.metrics, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: keyboard, bar: chrome.bar,
                           editing: chrome.editing, splitBack: activeTab?.navigation.canGoForward == true, labelWidth: 69,
                           noBack: activeTab?.features.contains(.history) != true, leadingCorner: leadingCorner,
                           safeLeading: safeLeading, safeTrailing: safeTrailing)
    }

    /// The screen's layers, with the modifiers that place them.
    @ViewBuilder private var screenStack: some View {
        let layout = toolbarLayout
        ZStack(alignment: .topLeading) {
            overview
                // Close All Tabs asks first, as Safari does: every tab closes with no way back.
                .confirmationDialog(confirmingCloseAll?.confirmTitle ?? "", isPresented: Binding(
                    get: { confirmingCloseAll != nil }, set: { if !$0 { confirmingCloseAll = nil } }
                ), titleVisibility: .hidden, presenting: confirmingCloseAll) { confirmation in
                    Button(confirmation.confirmTitle, role: .destructive) { closeAll(confirmation.ids) }
                        .accessibilityIdentifier("tabs.closeAll.confirm")
                    Button("Cancel", role: .cancel) {}
                } message: { confirmation in
                    Text(confirmation.message)
                }
                .onChange(of: overviewRequest?.wrappedValue) { _, request in
                    guard let request else { return }
                    overviewRequest?.wrappedValue = nil
                    takeOverviewRequest(request)
                }
                .background {
                    // A host bar's Back and Tabs fade with the kit's top row, on its animation, and take
                    // the strip's light or dark over the page (on iPhone too: a dark terminal theme in
                    // light mode drew pale Back and Tabs beside the strip's dark capsule).
                    if theme.metrics.hostBar, theme.metrics.barEdge == .top {
                        HostNavigationBarAlpha(alpha: chrome.editing ? 0 : chrome.drawerChrome,
                                               scheme: overviewVisible ? nil : bandScheme)
                    }
                }

            // A flight a card tapped on the arriving grid cut short, landing on its card.
            if zoomDriver.isDeparting, let still = departingFlight.still, let id = departingFlight.id,
               let index = tabs.firstIndex(where: { $0.id == id }) {
                let from = departingFlight.rect
                ZoomFrameReader(zoom: zoomDriver) { zoom in
                    if let flight = zoom.departing { departingLayer(flight, still: still, from: from, index: index) }
                }
            }

            if chrome.swiping, showsStrip {
                stripNeighbors
            } else if chrome.swiping {
                swipeNeighbor
            }

            // Into the grid's bars the page fades as the scroll edge softens the grid's own cards:
            // the active card scrolled under the top row or the bottom bar goes soft like its
            // neighbours, and a page zooming into a card that reaches the bar leaves (+) and the
            // count on top (cmux-next re-audit 3 #11). The stage draws that fade (`PageStage`,
            // `PageEdgeFade`'s stops); a cut-out band here drew a hard line through the active
            // card at the bar (Aziz, 2026-12-05).
            pageLayer
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                // VoiceOver's three-finger swipe left or right: the tab beside it, as a page swipe.
                .accessibilityScrollAction { edge in accessibilityPage(edge) }

            if chrome.editing {
                source.editingBackground(addressEditing)
                    .frame(width: size.width, height: size.height)
                    .transition(.opacity.animation(theme.motion.resolve(.easeInOut(duration: 0.1).delay(0.03))))
            }

            // The row comes in with the landing's dissolve (`LandingPage.fade`), not in one frame under
            // it: a chat's composer cut in on the frame its card became its page (2026-12-15). Only
            // when the phase changed in the same update (a zoom landed); it still goes in one frame
            // when the zoom starts, in the tap's own update, so no frame of the flight takes it down.
            ZStack {
            if activeTab != nil, zoomState.phase == .page, !chrome.swiping || showsStrip, !chrome.editing {
                // Above the toolbar, riding the keyboard while it is up; only on the settled page,
                // gone when the zoom starts (#73905).
                // With live pages beside the active one (`livePageTabs`), each has its own row, laid
                // out with its page and sliding with it, so the row a landing shows was there (and
                // measured) before. One row per tab, keyed by its view identity: another tab (a card
                // tapped on the grid) is another row, never the held one.
                ForEach(livePageTabs, id: \.viewID) { tab in
                    let isActive = tab.id == activeID
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        source.accessory(for: tab, context: contentContext(for: tab.id))
                            // On the row's own views, not on the full-screen frame below: there,
                            // `accessibilityHidden(false)` made the frame an unlabeled full-screen
                            // element whenever the row is empty (a terminal tab, whose key row and
                            // composer are its page's), drawn over the page, and it answered every
                            // accessibility hit test: VoiceOver could not reach the terminal's dock.
                            .accessibilityHidden(!isActive)
                            // Where the row is, for a page swipe that starts on it (a web page's
                            // address row pages; its page keeps its own drags).
                            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(TabsScreenSpace.name)) }) { frame in
                                paging.accessoryFrames[tab.viewID] = frame
                            }
                            .onDisappear { paging.accessoryFrames[tab.viewID] = nil }
                    }
                    // A top bar leaves the bottom to the accessory: it rests on the home indicator's inset.
                    .padding(.bottom, keyboard > 0 ? keyboard
                             : theme.metrics.barEdge == .top ? safeBottom : size.height - layout.capsule.minY + 8)
                    // Between the side insets: its controls stay clear of a side bar.
                    .padding(.leading, safeLeading)
                    .padding(.trailing, safeTrailing)
                    .frame(width: size.width, height: size.height)
                    .offset(x: livePageX(tab.id) + (livePagesOn && chrome.swiping ? chrome.swipeOffset : 0))
                    .allowsHitTesting(isActive && !(livePagesOn && chrome.swiping))
                }
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
            }
            // Animated only on the way in (`LandingPage.rowFade`): leaving the page in an animated
            // update kept the rows up for the fade, and a strip neighbour's row (a chat's composer)
            // slid across the bottom of the page for two frames as a pinch began.
            .animation(LandingPage.rowFade(onPage: zoomState.phase == .page).map { .easeOut(duration: $0) },
                       value: zoomState.phase == .page)

            // Out of the hierarchy on the settled grid (invisible there, and
            // accessibility tools list hidden views too).
            if zoomState.phase != .overview {
            // Held still while the zoom moves (`DormantGate`), as the page is: it only fades (the
            // opacity below), and given this body's closures on every frame of the zoom it ran
            // again on each. What it reads of `chrome` (expanding as the zoom heads to the page)
            // it observes on its own.
            let toolbar = DormantGate(dormant: zoomState.phase == .animating || zoomState.phase == .interactive) {
            TabsToolbar(chrome: chrome, tab: activeTab, bandScheme: bandScheme, size: size,
                        safeTop: safeTop, safeBottom: safeBottom,
                        safeLeading: safeLeading, safeTrailing: safeTrailing, keyboard: keyboard,
                        history: source.providesHistoryMenus ? { direction in
                            activeID.map { source.history(direction, for: $0) } ?? []
                        } : nil,
                        onHistoryItem: { item in if let id = activeID { source.goToHistoryItem(item, in: id) } },
                        onBack: { if let id = activeID { source.goBack(id) } },
                        onForward: { if let id = activeID { source.goForward(id) } },
                        historyStyle: historyStyle,
                        onLeave: { if let id = activeID { source.leave(id) } },
                        onPageBack: { if let id = activeID { source.goBackInPage(id) } },
                        onReload: { if let id = activeID { source.reloadOrStop(id) } },
                        onMenu: openMenu, onTabDrawer: openDrawer, onTabs: openOverview, onBeginEditing: beginEditing,
                        onEndEditing: { endEditing() }, onGo: go,
                        onSwipeChanged: swipeChanged, onSwipeEnded: swipeEnded,
                        onSwipeUpChanged: swipeUpChanged, onSwipeUpEnded: swipeUpEnded,
                        onSwipeCancelled: swipeCancelled,
                        strip: showsStrip ? ToolbarStrip(entries: stripEntries, activeID: stripShownID, liveID: activeID,
                                                         newTabIsPage: newTabIsPage,
                                                         newTabMenu: newTabMenuOpen && !source.newTabOptions.isEmpty ? source.newTabOptions : nil,
                                                         onNewTabPick: pickFromNewTabMenu, onNewTabMenuDismiss: dismissNewTabMenu,
                                                         onNewTabUnavailable: refuseNewTabIfUnavailable,
                                                         restToken: stripRestToken, drawerToken: stripDrawerToken,
                                                         onMove: stripMoved, onRelease: { stripReleased($0) }, quick: quickSlideContext,
                                                         follow: stripFollow) : nil)
            }
                .equatable()
            ZoomFrameReader(zoom: zoomDriver) { zoom in toolbar.opacity((1 - zoom.progress) * chrome.drawerChrome) }
                // Usable on the page, and while a zoom heads back to the page
                // (the tabs button then reverses it).
                .allowsHitTesting(!chrome.menuOpen && !chrome.contentPagingActive
                                  && (zoomState.pageInteractive || (zoomState.phase == .animating && !zoomState.headingToOverview)))
            }

            // The quick slide over the page: its rail, scrubber, drawer or counter.
            if let quick = quickSlideContext, stripGestureHosts.quickSlideLayer {
                QuickSlideLayer(context: quick, entries: stripEntries, activeIndex: stripShownIndex, preview: quickSlidePreview,
                                stills: quick.mode == .dock ? quickPreviews : nil)
                    .allowsHitTesting(!chrome.menuOpen)
            }

            // Kept mounted (transparent) so the droplet starts growing on
            // the first frame after the tap instead of after its first layout.
            if !overviewVisible, activeTab != nil {
                // The tab drawer shares the menu's rows and clocks: under it the droplet stays shut
                // and unseen (it showed through the drawer's glass, and as a circle beside the chip
                // when the drawer closed; Aziz's phone, 2026-12-04).
                let pageMenuOpen = chrome.menuOpen && drawerChip == nil
                let anchor = menuAnchor ?? layout.capsule
                let menuCapsule = menuAnchor.map { PageMenu.capsule(from: $0, screenWidth: size.width, menuWidth: theme.metrics.menuWidth,
                                                                    safeLeading: safeLeading, safeTrailing: safeTrailing) }
                    ?? layout.capsule
                PageMenu(groups: menuGroups,
                         origin: CGRect(x: anchor.minX, y: anchor.minY, width: theme.metrics.control, height: theme.metrics.control),
                         capsule: menuCapsule, topLimit: safeTop + 8,
                         // A top bar's menu drops down from it; one a page's bottom row opened grows up.
                         bottomLimit: theme.metrics.barEdge == .top && menuAnchor == nil ? size.height - max(keyboard, safeBottom) - 8 : nil,
                         expanded: menuExpanded && pageMenuOpen, contentVisible: menuContent && pageMenuOpen,
                         onDismiss: closeMenu, onSelect: { item in
                             closeMenu()
                             item.action()
                         })
                    .opacity(pageMenuOpen ? 1 : 0)
                    .allowsHitTesting(pageMenuOpen)
                    .accessibilityHidden(!pageMenuOpen)
            }

            // The tab's drawer, out of its chip in the top bar.
            if let drawerChip, !overviewVisible {
                TabDrawer(tab: activeTab, groups: menuGroups, bar: drawerBar, chip: drawerChip, screen: size,
                          bottomLimit: size.height - max(keyboard, safeBottom) - 8,
                          expanded: menuExpanded, contentVisible: menuContent,
                          onDismiss: { closeDrawer() }, onSelect: { item in
                              // The row's action waits for the drawer to be gone: under an open
                              // drawer the page takes no input, and a find bar raised then was
                              // taken down again as the page came back (Aziz's phone, 2026-12-04:
                              // "after clicking Find it sometimes auto-rids of the Find").
                              closeDrawer(then: item.action)
                          })
                    // A turned or resized screen moved the chip: the drawer closes where it stands.
                    .onChange(of: size) { _, _ in endDrawer() }
                    .onChange(of: activeID) { _, _ in endDrawer() }
                    #if DEBUG
                    // A recording's scripted close (`TabsKitDemo.tabMenu`).
                    .onReceive(NotificationCenter.default.publisher(for: TabsKitDemo.tabMenu)) { note in
                        if note.userInfo?[TabsKitDemo.openKey] as? Bool == false { closeDrawer() }
                    }
                    #endif
            }

            if let notice = source.notice {
                Text(notice)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.colors.label)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .cmuxTabsGlassEffect(.regular, in: .rect(cornerRadius: 20))
                    .padding(.horizontal, 24)
                    .padding(.leading, safeLeading)
                    .padding(.trailing, safeTrailing)
                    // Under a top bar, not over it.
                    .padding(.top, theme.metrics.barEdge == .top ? layout.capsule.maxY + 8 : safeTop + 8)
                    .frame(width: size.width, alignment: .top)
                    .onTapGesture { source.clearNotice() }
                    // Reduce Motion: a fade, no slide.
                    .transition(UIAccessibility.isReduceMotionEnabled ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    .task(id: notice) {
                        // Toast lifetime (a UI timeout, not synchronization).
                        try? await Task.sleep(for: .seconds(5))
                        if source.notice == notice { withAnimation(theme.motion.resolve(.default)) { source.clearNotice() } }
                    }
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // Every card under the screen (the grid's, the zoom's, the swipe's) shows this much of its page.
        .environment(\.tabsKitCardAspect, overviewLayout.cardPageAspect)
        // A sideways swipe on the page moves to the tab beside it (`ContentPaging`).
        .background { ContentPagingInstaller(handlers: contentPagingHandlers) }
        // The rect the dock copies the tab on screen from (`QuickSlidePreviewStore.captureActive`).
        .background { QuickSlideScreenAnchor(store: quickPreviews) }
        // The touches that hold costly drawings back (`TabsKitTouchQuiet`).
        .background { TouchQuietAnchor() }
        .coordinateSpace(.named(TabsScreenSpace.name))
        .gesture(ZoomPinchGesture(onTouchDown: { pinchTouchDown() }) { handlePinch($0) })
        .overlay(alignment: .topLeading) { StripProbeLabel() }
    }

    /// `screenStack` with the handlers of the strip, the dock, the grid and the active tab.
    private var screenWithTabEvents: some View {
        screenStack
        .onReceive(NotificationCenter.default.publisher(for: TabsKitStripProbe.pickNotification)) { note in
            guard StripProbe.shared != nil, let id = note.userInfo?["option"] as? String,
                  let option = source.newTabOptions.first(where: { $0.id == id }) else { return }
            pickFromNewTabMenu(option)
        }
        #if DEBUG
        // A recording's scripted page swipe (`TabsKitDemo.pageSwipe`).
        .onReceive(NotificationCenter.default.publisher(for: TabsKitDemo.pageSwipe)) { note in
            guard let dx = note.userInfo?[TabsKitDemo.translationKey] as? CGFloat else { return }
            demoPageSwipe(dx, duration: note.userInfo?[TabsKitDemo.durationKey] as? Double ?? 0.45)
        }
        #endif
        .onChange(of: overviewVisible) { _, visible in source.overviewVisibilityChanged(visible) }
        // The dock's stills follow the pane's tabs, and are drawn only between gestures.
        .onChange(of: quickPreviewPlan, initial: true) { _, plan in syncQuickPreviews(plan) }
        .onChange(of: quickPreviewsHeld, initial: true) { _, held in quickPreviews.held = held }
        .onChange(of: quickSlide.phase == .docking) { _, docking in
            guard docking else { return dockPagesAwake = false }
            Task { @MainActor in
                // After the dock's opening frames, which copy the screen and lay the dock out
                // (pacing, not synchronization: a release before this wakes the pages itself,
                // since the phase is then no longer `.docking`).
                try? await Task.sleep(for: Self.dockWakeDelay)
                dockPagesAwake = quickSlide.phase == .docking
            }
        }
        // A strip gesture whose view went before it ended (the grid opened by a second finger, the
        // address field taking the bar) ends here, the one place that outlives both views.
        .onChange(of: strandedStripGestures, initial: true) { _, stranded in endStranded(stranded) }
        // Leaving the foreground cancels the touches without ending their
        // gestures: a swipe up left part-way would keep the bar untouchable.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { releaseCancelledSwipeUp() }
        }
        .onChange(of: zoomState.phase == .overview ? safeTop : -1) { _, top in
            if top >= 0 { gridTop = top }
        }
        .onChange(of: zoomState.phase == .overview ? safeBottom : -1) { _, bottom in
            if bottom >= 0 { gridBottom = bottom }
        }
        .onChange(of: zoomState.phase == .overview) { _, onGrid in
            if onGrid {
                showStaticCardIfOffered()
            } else if let id = staticCardID {
                staticCardID = nil
                source.resumeLiveContent(id)
            }
        }
        // A tab that becomes active on the settled grid (the active one was
        // closed) is offered as a static card too, so it rides the reflow
        // with the other cards instead of appearing as the live page.
        .onChange(of: activeID) { old, new in
            // A tab the New Tab menu just made (its own field may already hold the keyboard).
            let madeByNewTab = old != nil && old == newTabPickedFrom
            // The same tab under another id (its backend renumbered it): not a tab switch.
            let newViewID = new.map { id in tabs.first { $0.id == id }?.viewID ?? id }
            let sameViews = TabSwitchKeyboard.takesOverViews(old: old, oldViewID: activeViewID, new: new, newViewID: newViewID)
            activeViewID = newViewID
            if let new {
                let viewID = tabs.first { $0.id == new }?.viewID ?? new
                StripProbe.note { log, now in
                    log.newTabOpened(id: new, at: now)
                    log.activated(new, viewID: viewID, at: now)
                }
            }
            // The tab a kind picked in the New Tab menu made: it slides in beside the one it was
            // picked over. Any other tab becoming active just takes the strip off the chip.
            if let from = newTabPickedFrom, old == from, let new { slideIntoNewTab(from: from, to: new) }
            // The tab just left: its card is retaken and its dock still drawn again from it.
            if let old, quickPreviewPlan.tabs.contains(where: { $0.id == old }) {
                source.refreshCardStill(for: old)
                quickPreviews.refresh(old)
            }
            if parkedOnNewTab { leaveNewTabPage() }
            // A new browser tab opens with its address field up, as Safari's does.
            let opensAddress = new.map { zoomState.phase == .page && source.takeAddressEditingRequest(for: $0) } ?? false
            // Another tab is the page now: the keyboard of the one that left goes with it, by
            // every route (a swipe, a chip, the quick slide, a link or notification that opens a
            // tab), as Safari's does (`TabSwitchKeyboard`). A tab the New Tab menu made keeps the
            // keyboard its own field raises (I24); the page left then lets its own go (a streamed
            // page that is no longer the active one).
            if TabSwitchKeyboard.leavingPageLetsGo(hadActive: old != nil, onPage: zoomState.phase == .page,
                                                   editingAddress: chrome.editing, opensAddress: opensAddress,
                                                   madeByNewTab: madeByNewTab, sameViews: sameViews) {
                endPageEditing()
            }
            if opensAddress { beginEditing() }
            if zoomState.phase == .overview { activeChangedOnGrid = true }
            landingPage.activeChanged(to: new)
            guard zoomState.phase == .overview, let new, new != staticCardID else { return }
            if let old, old == staticCardID { source.resumeLiveContent(old) }
            staticCardID = source.showStaticCard(for: new) ? new : nil
        }
    }

    // `body` is three pieces, each type-checked on its own: as one expression (the screen's
    // stack and every modifier on it) the compiler gave up on it ("unable to type-check this
    // expression in reasonable time", ios-sim-linux-build run 48996955262).
    var body: some View {
        screenWithTabEvents
        .onAppear {
            #if DEBUG
            TabsScreenTrace.note(zoomDriver, "appear")
            #endif
            zoomDriver.renderer = pageStage
            zoomDriver.onSettle = { phase in
                if phase == .page {
                    zoomTabId = nil
                    queuedOpen = nil
                    // The zoom has landed: the tab's live page takes its card's place, and the
                    // card dissolves into it.
                    if landingPage != LandingPage() {
                        withAnimation(theme.motion.resolve(.easeOut(duration: LandingPage.fade))) { landingPage.landed() }
                    }
                    // Already expanded when the zoom turned to the page
                    // (`onHeadingToPage`); this covers a pinch from the page
                    // that springs back.
                    chrome.expand(tap: true, theme)
                }
                if phase == .overview, let id = queuedOpen {
                    queuedOpen = nil
                    if source.tabs.contains(where: { $0.id == id }) { closeOverview(selecting: id) }
                } else if phase == .overview {
                    // The static card takes over in the frame the zoom
                    // settles in, not one update later (the page layer hid
                    // and the grid's card appeared a frame after landing).
                    showStaticCardIfOffered()
                }
            }
            // The page's toolbar comes back as the zoom turns toward the page,
            // so the page lands with the insets it keeps: expanding it after
            // landing moved the page's content under the finished zoom.
            zoomDriver.onHeadingToPage = {
                chrome.expand(tap: true, theme)
                source.overviewLeavingChanged(true)
            }
            zoomDriver.onTurnedBackToOverview = { source.overviewLeavingChanged(false) }
            // Reduce Motion: the screen as it was dissolves into the screen as it is.
            zoomDriver.onReducedMotionCut = { ScreenDissolve.run(over: quickPreviews.screen) }
        }
        // Both closures hold this screen, and with it the `@State` that holds the driver: kept
        // past the screen, the driver, this screen's state (the dock's stills, its cards) and the
        // source would never be freed. Set again when the screen comes back.
        .onDisappear {
            #if DEBUG
            TabsScreenTrace.note(zoomDriver, "disappear")
            #endif
            zoomDriver.renderer = nil
            zoomDriver.onSettle = nil
            zoomDriver.onHeadingToPage = nil
            zoomDriver.onTurnedBackToOverview = nil
            zoomDriver.onReducedMotionCut = nil
        }
        #if DEBUG
        // Screenshot harness: use the same action and menu as a toolbar tap, once the page has
        // settled and again each time another tab becomes the active one (a UI test pages the
        // strip to a tab, then reads that tab's page menu). The single delay is bounded and
        // cancelled when this screen disappears or the tab changes again.
        .task(id: activeID) {
            guard ProcessInfo.processInfo.arguments.contains("-tabs-kit-demo-page-menu") else { return }
            do { try await Task.sleep(for: .milliseconds(1_500)) } catch { return }
            guard !Task.isCancelled, activeTab?.features.contains(.pageMenu) == true else { return }
            openMenu()
        }
        #endif
        .onChange(of: isShowingOverview?.wrappedValue, initial: true) { _, wanted in
            guard let wanted, wanted != zoomState.headingToOverview else { return }
            if wanted { openOverview() } else { closeOverview(selecting: activeID) }
        }
        .onChange(of: zoomState.phase) { _, phase in
            if phase == .page || phase == .overview { newTabZoomID = nil }
            if phase != .overview { activeChangedOnGrid = false }
        }
        // The source, not `self` (which holds `cardSwipes` through its `@State`: a cycle).
        .onAppear { cardSwipes.isListed = { [source] id in source.tabs.contains { $0.id == id } } }
        // The pages beside the active one mount once the opened page has settled, one per frame
        // (`StripNeighbourWake`), and again each time the page comes back from the grid.
        .task(id: livePagesOn) {
            guard livePagesOn else { neighbourSides = 0; return }
            await StripNeighbourWake.run { neighbourSides = $0 }
        }
        .onChange(of: zoomState.headingToOverview) { _, heading in
            if let binding = isShowingOverview, binding.wrappedValue != heading { binding.wrappedValue = heading }
            // The page zooms into its card: its keyboard goes with it, as Safari's does. The page
            // stays mounted through the zoom and on the grid, so a keyboard its own view holds (a
            // streamed browser, a web page's field) stayed up over the grid until this (Aziz,
            // 2026-12-04). Only once the zoom heads to the grid (Tabs, a pinch or bar drag let go
            // toward it): a pinch let go short of it leaves the keyboard where it was. Whatever the
            // keyboard's height: a terminal's composer, resigned by UIKit as the pinch started and
            // given the keyboard back 70 ms later (`PageKeyboard`), had its keyboard queued behind
            // the hide, so the height read 0 when the pinch was let go and the keyboard rose over
            // the grid.
            if heading { PageKeyboard.end() }
        }
        // A keyboard a page takes back while the zoom heads to the grid or rests on it goes again:
        // UIKit hands a page's field the keyboard back whenever SwiftUI moves the page's view
        // (`PageKeyboard`), and that can come after the zoom turned toward the grid. Not while a
        // tab is being made from the grid: the new page puts its keyboard up as it opens.
        .onChange(of: keyboard) { _, height in
            if height > 0, zoomState.headingToOverview, pendingNewTab == nil { PageKeyboard.end() }
        }
        .onChange(of: source.newTabOptions.isEmpty) { _, empty in
            // The link went while the New Tab menu was open: the menu goes and the row rests on
            // the tab again; the chip stays, and its tap says why.
            guard empty, parkedOnNewTab else { return }
            leaveNewTabPage()
            stripRestToken += 1
        }
        .onChange(of: tabs.isEmpty, initial: true) { _, empty in
            // Closing the last tab opens a fresh one, as Safari does.
            guard empty, let option = source.newTabOptions.first else { return }
            if !overviewVisible {
                Task { _ = await source.createTab(option) }
            } else if zoomState.phase == .overview {
                // Safari never leaves an empty grid: a fresh tab grows in
                // at once (0.95 -> 1 in about 200 ms).
                newTab(option, zoom: .lastTabClosed)
            }
        }
    }

    /// The tab grid, kept mounted (hidden) so opening it does not pay for
    /// building it on the first animation frame.
    @ViewBuilder private var overview: some View {
        let hidden = zoomState.phase == .overview ? (staticCardID == activeID || gridDrawsActive ? nil : activeID) : (zoomTabId ?? activeID)
        // The cut-short flight's still stands for its card until it lands.
        let departing = zoomDriver.isDeparting ? departingFlight.id : nil
        let actions = bindOverviewActions()
        let pending = newTabSlot?.showsPlaceholder(in: tabs.map(\.id)) == true ? pendingNewTab : nil
        let swipeInteractive = zoomState.phase == .animating && zoomState.headingToOverview
        let controlsInteractive = overviewVisible && zoomState.headingToOverview
        // The grid runs again only when what it is given changed (`OverviewInputs`), not on
        // every frame of the zoom, which re-runs this body to move the page; while hidden it is
        // dormant: a change on the page (the toolbar collapsing, a tab's title) does not re-run it.
        let inputs = OverviewInputs(source: ObjectIdentifier(source), layout: overviewLayout, hiddenTabId: hidden, departingTabId: departing,
                                    gridInteractive: zoomState.gridInteractive, swipeInteractive: swipeInteractive,
                                    controlsInteractive: controlsInteractive, pending: pending, selecting: selectingTabs,
                                    isVisible: overviewVisible, isSettled: zoomState.phase == .overview, transition: zoomState.motion)
        DormantGate(dormant: !overviewVisible, inputs: inputs) {
        TabOverview(source: source, selecting: $selectingTabs, layout: overviewLayout, zoom: zoomDriver,
                    swipes: cardSwipes,
                    // On phones the page layer normally draws the active
                    // tab's card live on the settled grid. On the
                    // page and in the zoom it is the page itself, so its
                    // card is not built (a streaming chat's card re-rendered
                    // every token under the page).
                    hiddenTabId: hidden,
                    departingTabId: departing,
                    gridInteractive: zoomState.gridInteractive,
                    swipeInteractive: swipeInteractive,
                    controlsInteractive: controlsInteractive,
                    scroll: gridScroll, position: $overviewPosition,
                    onSelect: { actions.select($0) },
                    onClose: { id in await actions.close(id) },
                    onNewTab: { actions.newTab($0) },
                    onDone: { actions.done() },
                    onCloseAll: { actions.closeAll() },
                    pending: pending,
                    onScrolling: { actions.scrolling($0) },
                    onQueueSelect: { actions.queueSelect($0) },
                    onPressChanged: { actions.pressChanged($0) },
                    isVisible: overviewVisible,
                    isSettled: zoomState.phase == .overview,
                    transition: zoomState.motion)
        }
            .equatable()
            .opacity(overviewVisible ? 1 : 0)
            .allowsHitTesting(overviewVisible)
            .accessibilityHidden(!zoomState.gridInteractive)
    }

    /// A card tapped while the zoom heads to the grid opens now (`TabZoomDriver.openWhileArriving`):
    /// it zooms from its card at rest, as from the settled grid, while the page whose flight it cut
    /// short lands on its own card as a still of itself (the window's picture of the flight's rect,
    /// taken before anything changes). The tab already flying: the flight turns back. False when it
    /// cannot (no window to take the still from, Reduce Motion): the card opens once the page lands.
    private func openWhileArriving(_ id: String) -> Bool {
        guard zoomState.phase == .animating, zoomState.headingToOverview, tabs.contains(where: { $0.id == id }) else { return false }
        let flying = zoomTabId ?? activeID
        if id == flying {
            zoomDriver.go(toOverview: false)
            return true
        }
        guard !UIAccessibility.isReduceMotionEnabled, let flying, let anchor = quickPreviews.screen, let window = anchor.window else { return false }
        let rect = zoomGeometry().rect
        guard rect.width > 1, rect.height > 1,
              let still = window.resizableSnapshotView(from: anchor.convert(rect, to: window), afterScreenUpdates: false, withCapInsets: .zero)
        else { return false }
        still.isUserInteractionEnabled = false
        still.accessibilityElementsHidden = true
        departingFlight.id = flying
        departingFlight.still = still
        departingFlight.rect = rect
        landingPage.open(id, active: activeID, reduceMotion: false)
        if id != activeID { source.activate(id) }
        zoomTabId = id
        return zoomDriver.openWhileArriving()
    }

    /// The cut-short flight (`openWhileArriving`) on its way to its card: its still, from the rect
    /// it was taken at to the card, on the flight's own progress, with the zoom's corner and shadow.
    @ViewBuilder private func departingLayer(_ flight: TabZoomState, still: UIView, from: CGRect, index: Int) -> some View {
        let layout = overviewLayout
        let g = ZoomPresentation.make(phase: .animating, progress: flight.progress, offset: flight.offset, full: layout.seenRect,
                                      card: cardEndpoint(index), gridOrigin: .zero, screenRadius: theme.metrics.screenRadius,
                                      cardRadius: layout.cardRadius, settledPageRadius: 0,
                                      leadingScreenRadius: layout.coveredLeading > 0 ? 0 : nil, variant: zoomState.motion)
        StillView(view: still)
            .frame(width: from.width, height: from.height)
            .scaleEffect(from.width > 0 ? g.rect.width / from.width : 1, anchor: .topLeading)
            .frame(width: max(1, g.rect.width), height: max(1, g.rect.height), alignment: .topLeading)
            .clipShape(PageClip(radius: g.radius, leadingRadius: g.leadingRadius, spread: 0))
            .background {
                if g.shadow > 0 { CardShadow(radius: layout.cardRadius).opacity(g.shadow) }
            }
            .offset(x: g.rect.minX, y: g.rect.minY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// This run's grid actions, in the box the grid forwards to (`overviewActions`).
    private func bindOverviewActions() -> OverviewActions {
        let actions = overviewActions.box ?? OverviewActions()
        #if DEBUG
        if overviewActions.box == nil { OverviewActions.made[ObjectIdentifier(source), default: 0] += 1 }
        #endif
        overviewActions.box = actions
        actions.select = { closeOverview(selecting: $0) }
        actions.close = { id in await closeFromGrid(id) }
        actions.newTab = newTabFromOverview
        actions.done = { closeOverview(selecting: activeID) }
        actions.closeAll = { confirmingCloseAll = CloseAllConfirmation(ids: tabs.map(\.id)) }
        actions.scrolling = { source.overviewScrollingChanged($0) }
        actions.queueSelect = { id in
            // Safari opens a card tapped here at once.
            if openWhileArriving(id) { return }
            // Else when the page it leaves is on its card, not after the zoom's settling tail.
            queuedOpen = id
            zoomDriver.endOnArrival()
        }
        actions.pressChanged = { pressedCard = $0 }
        return actions
    }

    // MARK: Page

    /// A live page's context: the active tab's, or for a page beside it the same, not interactive.
    private func contentContext(for id: TabsKitTab.ID) -> TabsKitContentContext {
        var context = contentContext
        if id != activeID {
            context.isInteractive = false
            context.isActivePage = false
            // Beside the page on screen, the row is not moving and the dock is closed, or the page
            // zooms or the grid shows (`NeighbourPageVisibility`): nothing of it is drawn, and
            // nothing can bring it on screen before this changes. The dock opens over stills, so
            // its pages wake once it has opened (`dockPagesAwake`), not in the frames that open
            // it; any other quick slide wakes them at once.
            let quickSliding = quickSlide.phase != .idle && (quickSlide.phase != .docking || dockPagesAwake)
            context.isOffScreen = NeighbourPageVisibility.isOffScreen(
                phase: zoomState.phase, pausesHiddenPages: TabsKitDevSwitch.pausesHiddenPages,
                rowMoving: chrome.swiping || quickSliding || stripTapTarget != nil)
        }
        return context
    }

    private var contentContext: TabsKitContentContext {
        let barInset = ToolbarLayout.barInset(metrics: theme.metrics, size: size, safeTop: safeTop, safeBottom: safeBottom)
        let top = theme.metrics.barEdge == .top
        let chrome = chrome, theme = theme, strip = showsStrip
        var context = TabsKitContentContext(
            pageSize: size,
            safeAreaInsets: EdgeInsets(top: top ? barInset : safeTop, leading: safeLeading, bottom: top ? safeBottom : barInset,
                                       trailing: safeTrailing),
            // A page swipe keeps the page taking input until another tab is active: its keyboard
            // and first responder stay through a swipe that springs back (`ChromeState.contentPaging`).
            isInteractive: zoomState.pageInteractive && (!chrome.swiping || chrome.contentPaging) && !chrome.editing && !chrome.menuOpen,
            isZoomGestureActive: zoomPinchActive,
            isToolbarCollapsed: chrome.bar == .collapsed,
            onScroll: { dy in
                // The strip's bar stays: Conductor's toolbar never collapses into a pill.
                if !strip { chrome.pageDragged(dy, theme) }
            })
        context.showsTabStrip = strip
        context.isPageMenuOpen = chrome.menuOpen
        context.isQuickSliding = quickSlide.phase != .idle && quickSlide.phase != .railing
        context.onBeginAddressEditing = { self.beginEditing() }
        context.onOpenPageMenu = { anchor in self.openPageMenu(from: anchor) }
        return context
    }

    /// The active tab's live page. It stays at one place in the view tree
    /// in every phase: full screen on the page, the zoom's rect while it
    /// zooms, and its own card on the settled grid (live, following the
    /// grid's scroll). Only its scale, clip and offset change, so the
    /// client's view (a web view, a terminal) is never rebuilt or swapped,
    /// and the pixels on screen when a transition starts or ends are the
    /// same view's. It is laid out at full size and scaled into the rect.
    /// Until `isContentReady` says so, the tab's card covers it.
    @ViewBuilder private var pageLayer: some View {
        let phase = zoomState.phase
        let settled = phase == .page
        let asCard = phase == .overview && staticCardID != nil && staticCardID == activeID
        // The live pages are built here, between the zoom's frames; where they are drawn is the
        // frame's (`placedPage`, read in a `ZoomFrameReader`), so a frame of the zoom moves them
        // without running this body or theirs.
        let pages = pageSlots(phase: phase)
        let keep = pageKeepIDs
        ZoomFrameReader(zoom: zoomDriver) { zoom in
            placedPage(pages, keep: keep, zoom: zoom, phase: phase, asCard: asCard)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // Hidden under its lifted long-press preview too.
        .opacity(asCard || (phase == .overview && gridDrawsActive) || (phase == .overview && activeID != nil && cardSwipes.menuCard == activeID) ? 0
                 : phase == .overview ? (activeID.map { cardSwipes.opacity($0) } ?? 1) : 1)
        // On the settled grid this is the active card: it moves with the
        // grid's reflow (a closed tab, the lone-tab layout) instead of jumping.
        // Not while a new tab is being added: its zoom from the screen's
        // centre then started from the reflow's in-flight offset (it grew
        // from the top-left corner, re-audit kit D5).
        .animation(phase == .overview && pendingNewTab == nil && !activeChangedOnGrid
                   ? theme.motion.resolve(theme.motion.reflow) : nil, value: tabs.map(\.id))
        .accessibilityHidden(!settled)
        .tabsKitStatusBarStyle(overviewVisible ? nil : activeTab?.statusBarStyle)
    }

    /// The page layer's pages: the active tab's, and with the paged strip the live pages beside it
    /// (`livePageTabs`), each at its own place in the row: one host per tab in the stage
    /// (`PageStageController`), kept as the active tab changes, so landing on a page moves nothing
    /// in it. A page that leaves the row (a neighbour while the page zooms or the grid shows) is
    /// out of the window until it comes back, not a mounted view told to pause.
    private func pageSlots(phase: TabZoomState.Phase) -> [PageStage.PageSlot] {
        pageLayerTabs.map { tab in
            PageStage.PageSlot(id: AnyHashable(tab.viewID), content: AnyView(LazyPage { pageContent(tab, phase: phase) }), x: livePageX(tab.id),
                               // The page kept until the zoom lands (`LandingPage.departing`) is not drawn.
                               shown: !landingPage.keepsUnseen(tab.id, active: activeID), active: tab.id == activeID)
        }
    }

    /// Tabs whose page may come back to the row: the active page's strip neighbours. Their pages
    /// stay built (out of the window) while the page zooms or the grid shows.
    private var pageKeepIDs: Set<AnyHashable> {
        guard livePagesOn else { return [] }
        let entries = stripEntries
        let near = StripLivePages.indices(count: entries.count, active: stripActiveIndex)
        return Set(near.compactMap { i -> AnyHashable? in
            if case .tab(let tab) = entries[i] { AnyHashable(tab.viewID) } else { nil }
        })
    }

    /// One live page: the tab's content, or its card standing in.
    @ViewBuilder private func pageContent(_ tab: TabsKitTab, phase: TabZoomState.Phase) -> some View {
            // A card opened from the grid: its frozen card is the page until the zoom lands
            // (`LandingPage`); the live page is not built in the flight.
            let landing = landingPage.cardStandsIn(for: tab.id)
            ZStack(alignment: .topLeading) {
                if !landing {
                    // Held still while the zoom moves (`DormantGate`): it gets
                    // the zoom's first context (not interactive) once, instead
                    // of re-running its body on every frame of the zoom.
                    DormantGate(dormant: phase == .animating || phase == .interactive) {
                        source.content(for: tab, context: contentContext(for: tab.id))
                    }
                    .equatable()
                    .modifier(StripProbeMount(id: tab.viewID))
                    // At the landing it is whole under its card at once: the card is what fades.
                    .transition(.identity)
                }
                // Until the content is ready, and while a new tab grows from
                // the screen's centre, its card stands in (a web view that
                // was just created draws nothing for about 300 ms).
                if landing || (!landingPage.keepsUnseen(tab.id, active: activeID)
                               && (!source.isContentReady(tab.id) || (newTabZoomID == tab.id && phase != .page))) {
                    let blurs = newTabZoomID == tab.id && newTabZoom.blurs && phase != .page
                    let card = ScaledContent(pageSize: size) {
                        source.card(for: tab).environment(\.tabsKitCardAnchored, true)
                            .environment(\.tabsKitCardPageSize, size)
                            .environment(\.tabsKitCardOpening, !(phase == .overview || phase == .interactive || zoomState.headingToOverview))
                    }
                        .allowsHitTesting(false)
                    // Safari's new start page sharpens as it grows.
                    ZoomFrameReader(zoom: zoomDriver) { zoom in
                        card.blur(radius: blurs ? 8 * min(1, max(0, zoom.state.progress)) : 0)
                    }
                        // The landing dissolves it into the live page (`LandingPage.fade`);
                        // every other way out is a cut, as before.
                        .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    /// The page layer: the pages in the stage (`PageStage`), which places and moves them, and on
    /// the settled grid the card's close button. Read in a `ZoomFrameReader` for what a settled
    /// place follows (a toolbar swipe, a card's swipe), never for a frame of the zoom: a flight's
    /// frames are the render server's, a finger's the stage's.
    @ViewBuilder private func placedPage(_ pages: [PageStage.PageSlot], keep: Set<AnyHashable>, zoom: TabZoomDriver,
                                         phase: TabZoomState.Phase, asCard: Bool) -> some View {
        let touches = PageStage.takesTouches(phase: phase, swiping: chrome.swiping, editing: chrome.editing, asCard: asCard)
        // Without the card end: reading it reads the grid's scroll, and a scroll frame would run
        // this again (the settled card follows the scroll in the stage, `GridScrollTracker`).
        let geometry = pageFrameGeometry(withCardEnd: false)
        let placement = pagePlacement(phase: phase, geometry: geometry)
        ZStack(alignment: .topLeading) {
            PageIsland(stage: pageStage, placement: placement, pages: pages, keep: keep,
                       glyph: AnyView(CardCloseGlyph()), background: theme.colors.pageBackground, size: size,
                       closeSize: theme.metrics.cardClose, cardRadius: overviewLayout.cardRadius,
                       fadeLocations: geometry.fadeLocations, scroll: gridScroll,
                       takesTouches: touches, geometry: { pageFrameGeometry() })
                .frame(width: size.width, height: size.height)
                // Touches are the stage's own hit test (`takesTouches`), not `.allowsHitTesting`:
                // turning the island's interaction off resigns the field inside the page (UIKit
                // does that to a first responder in a view that stops taking touches), and the
                // page's host never moves container, so nothing gave it back. A pinch let go short
                // of the grid left the page without its keyboard.
            // The card's close button on the settled grid: the active card's, over the live page
            // (the stage draws it in a flight, riding the zooming corner). Not in Select Tabs (a
            // card has the mode's mark there), nor for a new tab growing from the screen's centre.
            if phase == .overview, zoomTabId != TabsScreenSpace.newTabMarker, !selectingTabs, let id = activeID {
                let close = geometry.cardFrame(settledCardRect).closeFrame(size: theme.metrics.cardClose)
                let opacity = zoom.chrome.closeOpacity
                Button {
                    if !UIAccessibility.isReduceMotionEnabled { cardSwipes.holdCountForTapClose(max(1, tabs.count)) }
                    Task { _ = await closeFromGrid(id) }
                } label: {
                    CardCloseGlyph().padding(OverviewLayout.closeInset).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .opacity(opacity)
                .allowsHitTesting(opacity > 0.5)
                .accessibilityLabel("Close \(activeTab?.title ?? "")")
                .accessibilityIdentifier("xmark")
                .modifier(GridFollowOffset(origin: CGPoint(x: close.minX - OverviewLayout.closeInset, y: close.minY - OverviewLayout.closeInset),
                                           scroll: gridScroll))
                // Under the bars it fades as the page does (`PageEdgeFade` on the grid).
                .mask { PageEdgeFade(layout: overviewLayout, shown: 1).frame(width: size.width, height: size.height) }
            }
        }
    }

    /// Where the stage puts the page when no flight or finger moves it.
    private func pagePlacement(phase: TabZoomState.Phase, geometry: PageFrameGeometry) -> PageStage.Placement {
        switch phase {
        case .page:
            .settled(geometry.pageFrame(size: size, radius: chrome.swiping && !showsStrip ? theme.metrics.screenRadius : 0,
                                        offsetX: chrome.swiping ? chrome.swipeOffset : 0,
                                        spread: livePageTabs.count > 1 ? size.width * CGFloat(max(1, stripEntries.count)) : 0))
        case .overview:
            .settled(geometry.cardFrame(settledCardRect))
        case .animating, .interactive:
            .moving
        }
    }

    /// The active card on the settled grid (content coordinates), as a swipe moves it.
    private var settledCardRect: CGRect {
        activeCardContentRect.offsetBy(dx: (activeID.map { cardSwipes.offset($0) } ?? 0) + (chrome.swiping ? chrome.swipeOffset : 0), dy: 0)
    }

    /// What the zooming page's frames are made of now (`PageFrameGeometry`): read by the stage when
    /// a flight starts or turns, so it aims at the card the screen aims at then.
    private func pageFrameGeometry(withCardEnd: Bool = true) -> PageFrameGeometry {
        let layout = overviewLayout
        let end = withCardEnd ? zoomEndpointBase() : (rect: CGRect.zero, scalesWithGrid: false)
        return PageFrameGeometry(layout: layout, full: layout.seenRect, card: end.rect, cardScalesWithGrid: end.scalesWithGrid,
                                 screenRadius: theme.metrics.screenRadius, cardRadius: layout.cardRadius,
                                 leadingScreenRadius: layout.coveredLeading > 0 ? 0 : nil, variant: zoomState.motion,
                                 cardContentOffset: activeID.map { source.zoomContentOffset(for: $0, visibleHeight: layout.cardPageHeight) } ?? 0,
                                 closeSize: theme.metrics.cardClose,
                                 drawsClose: zoomTabId != TabsScreenSpace.newTabMarker && !selectingTabs && activeID != nil)
    }

    /// The active tab's card in the grid's content coordinates.
    private var activeCardContentRect: CGRect {
        let index = activeIndex ?? 0
        return overviewLayout.holding(index).card(index)
    }

    private func showStaticCardIfOffered() {
        guard zoomState.phase == .overview, let id = activeID, staticCardID != id, source.showStaticCard(for: id) else { return }
        staticCardID = id
    }

    /// The tab beside the page during a toolbar swipe (its card content at
    /// full size), or an empty page past the last tab.
    @ViewBuilder private var swipeNeighbor: some View {
        let pitch = size.width + 12
        let offset = chrome.swipeOffset
        let progress = min(1, abs(offset) / pitch)
        let neighbor = swipeNeighborTab(for: offset)
        ZStack(alignment: .topLeading) {
            theme.colors.pageBackground
            if let neighbor {
                Group {
                    if case .tab(let tab) = neighbor {
                        ScaledContent(pageSize: size) { source.card(for: tab).environment(\.tabsKitCardPageSize, size) }
                    } else {
                        theme.colors.pageBackground
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(.rect(cornerRadius: theme.metrics.screenRadius, style: .continuous))
                .scaleEffect(0.93 + 0.07 * progress)
                .blur(radius: 6 * (1 - progress))
                .offset(x: offset + (offset < 0 ? pitch : -pitch))
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    private enum SwipeNeighbor {
        case tab(TabsKitTab)
        /// Past the last tab: a swipe there creates a tab.
        case newTab
    }

    private func swipeNeighborTab(for offset: CGFloat) -> SwipeNeighbor? {
        guard let index = activeIndex, offset != 0 else { return nil }
        let next = offset < 0 ? index + 1 : index - 1
        guard next >= 0 else { return nil }
        // A page swipe past the last tab rubber-bands; it never makes a tab.
        guard next < tabs.count else { return chrome.contentPaging ? nil : .newTab }
        return .tab(tabs[next])
    }

    // MARK: Zoom geometry

    /// The zooming tab's rect: full screen at progress 0 (what is seen of the page: past the column
    /// over its leading inset, square there, `coveredLeading`), its card at 1, plus the pinch's free
    /// offset. The card end is read every frame, so it follows the grid's scroll offset and layout
    /// changes mid-flight.
    private func zoomGeometry() -> ZoomPresentation {
        let layout = overviewLayout
        let now = zoomDriver.current
        return ZoomPresentation.make(phase: .animating, progress: now.progress, offset: now.offset, full: layout.seenRect,
                                     card: zoomEndpoint(), gridOrigin: .zero, screenRadius: theme.metrics.screenRadius,
                                     cardRadius: layout.cardRadius, settledPageRadius: 0,
                                     leadingScreenRadius: layout.coveredLeading > 0 ? 0 : nil, variant: zoomState.motion)
    }

    private func zoomPath() -> ZoomRectPath { ZoomRectPath(full: overviewLayout.seenRect, card: zoomEndpoint()) }

    /// The zoom's card end: the card's frame in the grid's content converted
    /// to the screen through the grid's reported content origin, or the
    /// layout at the last known offset before the grid has reported.
    private func zoomEndpoint() -> CGRect {
        if let id = newTabZoomID, id == zoomTabId {
            guard newTabZoom.fromLoneSlot else { return newTabZoom.rect(in: fullRect) }
            let lone = OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: 1,
                                      safeLeading: safeLeading, safeTrailing: safeTrailing, wholePageCards: wholePageCards, barBottom: hostBarBottom, adaptiveColumns: UIDevice.current.userInterfaceIdiom == .pad)
            return lone.zoomScaled(lone.zoomEndpoint(0, contentOrigin: gridContentOrigin, fallbackOffset: overviewScroll), shown: zoomDriver.shown, variant: zoomState.motion)
        }
        let index: Int
        if zoomTabId == TabsScreenSpace.newTabMarker {
            index = tabs.count
        } else {
            index = zoomTabId.flatMap { id in tabs.firstIndex { $0.id == id } } ?? (activeIndex ?? 0)
        }
        return cardEndpoint(index)
    }

    /// `zoomEndpoint` before the grid's settle scale: the rect, and whether that scale applies to it.
    private func zoomEndpointBase() -> (rect: CGRect, scalesWithGrid: Bool) {
        if let id = newTabZoomID, id == zoomTabId {
            guard newTabZoom.fromLoneSlot else { return (newTabZoom.rect(in: fullRect), false) }
            let lone = OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: 1,
                                      safeLeading: safeLeading, safeTrailing: safeTrailing, wholePageCards: wholePageCards, barBottom: hostBarBottom, adaptiveColumns: UIDevice.current.userInterfaceIdiom == .pad)
            return (lone.zoomEndpoint(0, contentOrigin: gridContentOrigin, fallbackOffset: overviewScroll), true)
        }
        let index: Int
        if zoomTabId == TabsScreenSpace.newTabMarker {
            index = tabs.count
        } else {
            index = zoomTabId.flatMap { id in tabs.firstIndex { $0.id == id } } ?? (activeIndex ?? 0)
        }
        return (overviewLayout.holding(index).zoomEndpoint(index, contentOrigin: gridContentOrigin, fallbackOffset: overviewScroll), true)
    }

    /// Card `index`'s frame on screen, as the grid draws it now (its settle scale included).
    private func cardEndpoint(_ index: Int) -> CGRect {
        overviewLayout.zoomScaled(overviewLayout.holding(index).zoomEndpoint(index, contentOrigin: gridContentOrigin, fallbackOffset: overviewScroll),
                                  shown: zoomDriver.shown, variant: zoomState.motion)
    }

    // MARK: Address editing

    private var addressEditing: TabsKitAddressEditing {
        TabsKitAddressEditing(query: chrome.editText, tab: activeTab, tabs: tabs, safeTop: safeTop,
                              safeLeading: safeLeading, safeTrailing: safeTrailing,
                              onGo: { go($0) },
                              onSwitch: { id in
                                  source.activate(id)
                                  endEditing()
                              })
    }

    private func beginEditing() {
        guard !chrome.editing, activeTab?.features.contains(.addressEditing) ?? true else { return }
        if case .url(_, let text, _)? = activeTab?.address { chrome.editText = text } else { chrome.editText = "" }
        withAnimation(theme.motion.resolve(theme.motion.keyboard)) { chrome.editing = true }
    }

    private func endEditing() {
        guard chrome.editing else { return }
        endPageEditing()
        withAnimation(theme.motion.resolve(theme.motion.editEnd)) { chrome.editing = false }
    }

    /// Takes the keyboard from whatever holds it on this screen: the address field, or a view
    /// inside the page (a composer, a web view's field, a streamed page's key input). Each page
    /// follows its own view's resign (a streamed page's Keyboard button comes back).
    private func endPageEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func go(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let id = activeID { source.navigate(id, to: trimmed) }
        endEditing()
    }

    // MARK: Page menu

    private func openMenu() { openPageMenu(from: nil) }

    /// `anchor`: the capsule a page's own row opened it from (nil: the bar's capsule).
    private func openPageMenu(from anchor: CGRect?) {
        // Beside the drawer the source may make the menu a second way into it.
        if showsStrip, !chrome.menuOpen, let tab = activeTab, source.pageMenuOpensTabDrawer(for: tab) {
            stripDrawerToken += 1
            return
        }
        menuAnchor = anchor
        menuGroups = activeTab.map { source.pageMenu(for: $0, from: .pageMenu(besideDrawer: showsStrip)) } ?? []
        chrome.menuOpen = true
        menuExpanded = false
        menuContent = false
        withAnimation(theme.motion.resolve(theme.motion.menu)) { menuExpanded = true }
        withAnimation(theme.motion.resolve(.linear(duration: 0.12).delay(0.08))) { menuContent = true }
    }

    private func closeMenu() {
        withAnimation(theme.motion.resolve(.linear(duration: 0.1))) { menuContent = false }
        withAnimation(theme.motion.resolve(.spring(response: 0.3, dampingFraction: 0.9))) { menuExpanded = false } completion: {
            chrome.menuOpen = false
        }
    }

    // MARK: Tab drawer

    /// The active chip's tap: the tab's menu opens out of the chip's capsule.
    private func openDrawer(from chip: CGRect) {
        guard !chrome.menuOpen, activeTab != nil else { return }
        // The drawer lists a submenu's rows inline.
        menuGroups = activeTab.map { TabsKitMenuItem.flattened(source.pageMenu(for: $0, from: .tabDrawer)) } ?? []
        guard !menuGroups.isEmpty else { return }
        drawerBar = activeTab.flatMap { source.drawerBar(for: $0) }
        menuExpanded = false
        menuContent = false
        drawerChip = chip
        chrome.menuOpen = true
        chrome.drawerOpen = true
        // On the next turn of the run loop: the drawer's first frame is the chip's own.
        DispatchQueue.main.async {
            guard drawerChip != nil else { return }
            withAnimation(theme.motion.resolve(.spring(response: 0.36, dampingFraction: 0.86))) { menuExpanded = true }
            withAnimation(theme.motion.resolve(.easeOut(duration: 0.16).delay(0.06))) { menuContent = true }
            withAnimation(theme.motion.resolve(.easeOut(duration: 0.14))) { chrome.drawerChrome = 0 }
        }
    }

    /// `then`: a picked row's action, run once the drawer is gone and the page takes input again.
    private func closeDrawer(then action: (@MainActor () -> Void)? = nil) {
        guard drawerChip != nil else { return }
        // On the next turn of the run loop: the page has heard that the menu closed.
        let finish = {
            endDrawer()
            if let action { Task { @MainActor in action() } }
        }
        // Already shut (a second tap while it closes): gone at once, never left over the bar.
        guard menuExpanded else { return finish() }
        withAnimation(theme.motion.resolve(.easeIn(duration: 0.1))) { menuContent = false }
        withAnimation(theme.motion.resolve(.easeOut(duration: 0.2).delay(0.06))) { chrome.drawerChrome = 1 }
        withAnimation(theme.motion.resolve(.spring(response: 0.3, dampingFraction: 0.92))) { menuExpanded = false } completion: {
            // A drawer reopened before this one finished closing keeps its state.
            if !menuExpanded { finish() } else if let action { action() }
        }
    }

    /// The drawer is gone at once and the chip is the strip's again.
    private func endDrawer() {
        guard drawerChip != nil else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            drawerChip = nil
            menuExpanded = false
            menuContent = false
            chrome.drawerOpen = false
            chrome.drawerChrome = 1
            chrome.menuOpen = false
        }
    }

    // MARK: Tab grid

    /// Prepares the grid when it is about to appear from the page.
    private func prepareOverview(revealing index: Int, count: Int) {
        source.overviewWillAppear()
        // Safari: before the page shrinks into its card, the grid jumps (no
        // animation) so the card is fully on screen.
        let grid = OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: count, pinned: pinnedCount,
                                  safeLeading: safeLeading, safeTrailing: safeTrailing, wholePageCards: wholePageCards, barBottom: hostBarBottom, adaptiveColumns: UIDevice.current.userInterfaceIdiom == .pad)
        let offset = grid.offset(revealing: index, from: overviewScroll)
        if abs(offset - overviewScroll) > 0.5 {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { overviewPosition = ScrollPosition(y: offset) }
            // The zoom aims at the new slot from its first frame.
            gridScroll.offset = offset
        }
    }

    /// Tabs button: page -> grid, or reverse a zoom that is heading to the page.
    private func openOverview() {
        if chrome.editing { endEditing() }
        if parkedOnNewTab { leaveNewTabPage() }
        if zoomState.phase == .page {
            zoomTabId = activeID
            prepareOverview(revealing: activeIndex ?? 0, count: tabs.count)
        }
        zoomDriver.go(toOverview: true)
    }

    /// Done or a card: grid -> page, or reverse a zoom heading to the grid.
    private func closeOverview(selecting tabId: String?) {
        guard overviewVisible else { return }
        if zoomState.phase == .overview {
            guard let tabId, tabs.contains(where: { $0.id == tabId }) else {
                if tabs.isEmpty {
                    if let option = source.newTabOptions.first { newTabFromOverview(option) }
                } else {
                    if activeID == nil, let first = tabs.first { source.activate(first.id) }
                    zoomTabId = activeID ?? tabs.first?.id
                    zoomDriver.go(toOverview: false)
                }
                return
            }
            landingPage.open(tabId, active: activeID, reduceMotion: UIAccessibility.isReduceMotionEnabled)
            if tabId != activeID { source.activate(tabId) }
            zoomTabId = tabId
        }
        zoomDriver.go(toOverview: false)
    }

    /// (+): the new tab's card goes into the grid at once (placeholder in
    /// its slot, until the source lists the tab, which then takes that slot
    /// in place); the zoom grows from that slot once the client created the
    /// tab, on Safari's new-tab spring. A refused create leaves the grid as
    /// it was.
    private func newTabFromOverview(_ option: TabsKitNewTabOption) { newTab(option, zoom: .plus) }

    /// The host's grid More asked for a step of the kit's (`TabsKitOverviewRequest`): the same
    /// step as the kit's own control for it, on the grid only.
    private func takeOverviewRequest(_ request: TabsKitOverviewRequest) {
        switch request {
        case .closeAll:
            if !tabs.isEmpty { confirmingCloseAll = CloseAllConfirmation(ids: tabs.map(\.id)) }
        case .selectTabs:
            // A card's Select Tabs, with no card chosen yet (Safari's Select Tabs from its menu).
            guard overviewVisible, zoomState.phase == .overview, !tabs.isEmpty, !selectingTabs else { return }
            selectingTabs = true
            source.overviewSelectingChanged(true)
        case let .newTab(option):
            // The grid's (+), as tapped.
            guard source.newTabOptions.contains(option) else { return }
            newTabFromOverview(option)
        }
    }

    private func newTab(_ option: TabsKitNewTabOption, zoom: NewTabZoom) {
        guard zoomState.phase == .overview, pendingNewTab == nil else { return }
        newTabZoom = zoom
        pendingNewTab = option
        newTabSlot = NewTabSlot(baseline: tabs.map(\.id))
        Task {
            let id = await source.createTab(option)
            withAnimation(theme.motion.resolve(theme.motion.reflow)) {
                pendingNewTab = nil
                newTabSlot = nil
            }
            guard let id else { return }
            openCreated(id)
        }
    }

    /// Grows a just-created tab from the screen's centre (grid only).
    private func openCreated(_ id: String) {
        guard zoomState.phase == .overview, tabs.contains(where: { $0.id == id }) else { return }
        if activeID != id { source.activate(id) }
        zoomTabId = id
        newTabZoomID = id
        zoomDriver.openNewTab(spring: newTabZoom.spring)
    }

    private func closeAll(_ ids: [String]) {
        Task { for id in ids { _ = await source.close(id) } }
        if let option = source.newTabOptions.first { newTabFromOverview(option) }
    }

    // MARK: Pinch

    /// Every pinch on the screen comes here. The decision is local and
    /// immediate: a pinch-in past 0.96 on a page that could not zoom out when
    /// the pinch began (`PagePinch`, Safari's rule), a pinch-out past 1.04 on
    /// a grid card, or any pinch while a zoom is running (it grabs the zoom
    /// where it is). Otherwise the pinch belongs to the page or the grid.
    private func handlePinch(_ sample: PinchSample) {
        let session = pinchSession
        switch sample.phase {
        case .began:
            beginPinch(sample)
            decide(sample)
        case .changed:
            if session.start == nil { beginPinch(sample) }
            if session.decision == .pending { decide(sample) }
            if session.decision == .engaged { track(sample) }
        case .ended:
            if session.decision == .engaged { releasePinch(sample) }
            session.reset()
            zoomPinchActive = false
        }
    }

    /// A finger came down with no pinch running: whether the page could zoom out now, before its
    /// own pinch moves its zoom (a page a step above its smallest zoom reads at it a frame later).
    private func pinchTouchDown() {
        pinchSession.touchDownCanZoomOut = zoomState.phase == .page ? pageCanZoomOut() : nil
    }

    private func pageCanZoomOut() -> Bool {
        guard let activeID else { return false }
        return activeTab?.navigation.isZoomedIn == true || source.contentCanZoomOut(activeID)
    }

    private func beginPinch(_ sample: PinchSample) {
        let session = pinchSession
        let couldZoomOut = session.touchDownCanZoomOut ?? (zoomState.phase == .page && pageCanZoomOut())
        session.touchDownCanZoomOut = nil
        session.reset()
        session.pageCouldZoomOut = couldZoomOut
        session.start = sample
        session.startRect = zoomGeometry().rect
        session.startedFromOverview = zoomState.phase == .overview
    }

    private func decide(_ sample: PinchSample) {
        let session = pinchSession
        guard let start = session.start else { return }
        if session.movementStart == nil, abs(sample.scale - 1) > 0.005 { session.movementStart = sample.time }
        let moving = session.movementStart.map { sample.time - $0 } ?? 0
        switch zoomState.phase {
        case .animating, .interactive:
            engage()
        case .page:
            guard !chrome.editing, !chrome.menuOpen, !chrome.swiping, activeTab != nil else {
                session.decision = .rejected
                return
            }
            switch PagePinch.decide(couldZoomOut: session.pageCouldZoomOut, scale: sample.scale) {
            case .engaged:
                zoomTabId = activeID
                prepareOverview(revealing: activeIndex ?? 0, count: tabs.count)
                engage()
            case .rejected:
                session.decision = .rejected
            case .pending:
                break
            }
        case .overview:
            guard let id = cardTab(at: start.centroid) else {
                session.decision = .rejected
                return
            }
            if sample.scale >= ZoomPinchSession.engageOut {
                // The page layer shows the active tab: make the pinched card's tab active.
                landingPage.open(id, active: activeID, reduceMotion: false)
                if id != activeID { source.activate(id) }
                zoomTabId = id
                session.startRect = zoomEndpoint()
                engage()
            } else if moving > ZoomPinchSession.decisionWindow || sample.scale < 1 {
                session.decision = .rejected
            }
        }
    }

    /// Starts tracking from the rect as presented when the fingers came
    /// down, under the start centroid.
    private func engage() {
        let session = pinchSession
        guard let start = session.start else { return }
        session.decision = .engaged
        session.tracker = PinchTracker(startRect: session.startRect, startCentroid: start.centroid)
        zoomDriver.beginInteraction()
        zoomPinchActive = true
    }

    private func track(_ sample: PinchSample) {
        let session = pinchSession
        guard let tracker = session.tracker else { return }
        let s = tracker.state(scale: sample.scale, centroid: sample.centroid, path: zoomPath())
        session.record(sample.time, s.progress, s.offset)
        let v = session.velocity()
        zoomDriver.updateInteraction(progress: s.progress, offset: s.offset, velocity: v.p, offsetVelocity: v.o)
    }

    private func releasePinch(_ sample: PinchSample) {
        let v = pinchSession.velocity()
        let toOverview = PinchTracker.releaseToOverview(progress: zoomDriver.current.progress, velocity: v.p,
                                                        startedFromOverview: pinchSession.startedFromOverview, path: zoomPath())
        zoomDriver.release(toOverview: toOverview)
    }

    /// The tab whose card is under `point` (screen coordinates).
    private func cardTab(at point: CGPoint) -> String? {
        let grid = overviewLayout
        for (i, tab) in tabs.enumerated()
        where grid.zoomEndpoint(i, contentOrigin: gridContentOrigin, fallbackOffset: overviewScroll).contains(point) {
            return tab.id
        }
        return nil
    }

    // MARK: Toolbar swipe

    /// Swipe up on the bar: the page shrinks toward its card under the
    /// finger, 1:1 with its travel; nothing runs on its own clock while the
    /// finger is down.
    private func swipeUpChanged(_ up: CGFloat, _ velocity: CGFloat) {
        if zoomState.phase == .page {
            guard !chrome.swiping, activeID != nil else { return }
            zoomTabId = activeID
            prepareOverview(revealing: activeIndex ?? 0, count: tabs.count)
            barSwipe = BarSwipe.Tracking(path: zoomPath())
            zoomDriver.beginInteraction()
        }
        guard zoomState.phase == .interactive, !zoomPinchActive, let barSwipe else { return }
        zoomDriver.updateInteraction(progress: barSwipe.progress(up: up), velocity: barSwipe.velocity(velocity))
    }

    /// Release: on to the grid or back to the page on the release spring,
    /// which starts at the finger's speed.
    private func swipeUpEnded(_ up: CGFloat, _ velocity: CGFloat) {
        let tracking = barSwipe
        barSwipe = nil
        guard zoomState.phase == .interactive, !zoomPinchActive else { return }
        let swipe = tracking ?? BarSwipe.Tracking(path: zoomPath())
        let progress = swipe.progress(up: up)
        let v = swipe.velocity(velocity)
        zoomDriver.updateInteraction(progress: progress, velocity: v)
        zoomDriver.release(toOverview: BarSwipe.releaseToOverview(progress: progress, velocity: v))
    }

    /// The system cancelled a bar drag (no end event): a sideways swipe
    /// springs back to its page, a swipe up settles at the nearer end.
    private func swipeCancelled(_ axis: BarSwipe.Axis) {
        switch axis {
        case .horizontal: if chrome.swiping { swipeEnded(0, 0) }
        case .up: releaseCancelledSwipeUp()
        case .down: break
        }
    }

    /// Releases a zoom left interactive by a swipe that never ended, from
    /// where the page is, at rest.
    private func releaseCancelledSwipeUp() {
        barSwipe = nil
        guard BarSwipe.releasesOnCancel(phase: zoomState.phase, pinchActive: zoomPinchActive) else { return }
        let progress = zoomDriver.current.progress
        zoomDriver.updateInteraction(progress: progress, velocity: 0)
        zoomDriver.release(toOverview: BarSwipe.releaseToOverviewOnCancel(progress: progress))
    }

    /// Closing from the grid: the active card is first handed to the grid
    /// (one update), so its removal fades and shrinks the card instead of
    /// the live page vanishing in one frame.
    private func closeFromGrid(_ id: String) async -> Bool {
        if id == activeID, zoomState.phase == .overview, !activeChangedOnGrid {
            activeChangedOnGrid = true
            await Task.yield()
        }
        return await source.close(id)
    }

    // MARK: Paged strip

    /// The top bar shows the paged strip of the workspace's tabs (`TabsKitToolbarStyle.pagedTabs`).
    private var showsStrip: Bool {
        theme.metrics.toolbarStyle == .pagedTabs && theme.metrics.barEdge == .top && activeTab != nil
    }

    /// Over the active page's top color the bar takes its light or dark, as the status bar does:
    /// a black terminal in light mode reads white chip titles, not black ones. The kit draws no
    /// band of that color: each page's own scroll edge effect (or, for a page with no scroll
    /// view, its own top fill) is what shows under the bar (Aziz, 2026-12-03: a hand-made band
    /// read as an artificial grey strip over a black chat).
    private var bandScheme: ColorScheme? {
        guard showsStrip, !chrome.editing else { return nil }
        return activeTab?.toolbarColorScheme(in: colorScheme)
    }

    /// The strip's pages: every pane's tabs (`TabsDataSource.stripTabs`), then New Tab. A chip of
    /// another pane is a page like any other: a swipe crosses from one pane into the next, and
    /// landing on it opens that tab. New Tab is there whether or not the source can make a tab now
    /// (Aziz, 2026-12-09: the + "often disappears when the connection isn't active"): with no
    /// options, a tap on it says why (`TabsDataSource.newTabUnavailable`).
    private var stripEntries: [StripEntry] {
        guard let id = activeID else { return [] }
        return StripEntry.row(source.stripTabs(for: id), activeID: id, activeTab: activeTab)
    }

    /// Asked at the tap, never from a render (the source's options can change unobserved): with
    /// no option, the source says why and the tap does nothing else.
    private func refuseNewTabIfUnavailable() -> Bool {
        guard source.newTabOptions.isEmpty else { return false }
        source.newTabUnavailable()
        return true
    }

    private var stripActiveIndex: Int { stripEntries.firstIndex { $0.id == activeID } ?? 0 }

    // MARK: Quick slide

    /// The entry the strip rests on (the New Tab chip while its menu is open), as an index.
    private var stripShownIndex: Int { stripEntries.firstIndex { $0.id == stripShownID } ?? stripActiveIndex }

    /// The strip's quick slide, when the theme turns one on.
    private var quickSlideContext: QuickSlideContext? {
        let mode = theme.metrics.quickSlide
        guard showsStrip, mode != .off else { return nil }
        let layout = toolbarLayout
        let bottom = size.height - max(keyboard, safeBottom)
        var geometry = quickSlideBand
        geometry.strip = layout.stripFrame(metrics: theme.metrics)
        geometry.count = stripEntries.count
        // The rail stops above the composer and the terminal's key row.
        geometry.railBottom = bottom - 96
        geometry.dropBottom = bottom - 12
        return QuickSlideContext(mode: mode, state: quickSlide, geometry: geometry, onJump: quickJump,
                                 landing: theme.metrics.quickSlideLanding, screenRadius: theme.metrics.screenRadius)
    }

    /// The quick slide's screen and its band (`QuickSlideGeometry.bandCards`: the dock's card and its
    /// stills show the band as the grid's cards do); the strip's place is the context's.
    private var quickSlideBand: QuickSlideGeometry {
        QuickSlideGeometry(size: size, strip: .zero, count: 0, railBottom: 0, dropBottom: 0,
                           safeLeading: safeLeading, safeTrailing: safeTrailing, bandCards: wholePageCards,
                           coveredLeading: coveredLeading)
    }

    /// Whether the strip (in the toolbar, gone on the settled grid and under the address field)
    /// and the quick slide's layer (on the settled page) are mounted: the views whose handlers end
    /// a strip gesture.
    private var stripGestureHosts: StripGestureHosts {
        StripGestureHosts(zoom: zoomState.phase, showsStrip: showsStrip, quickSlide: theme.metrics.quickSlide != .off,
                          editing: chrome.editing)
    }

    /// A strip gesture whose view went before it ended.
    private var strandedStripGestures: StripGestureHosts.Stranded {
        stripGestureHosts.stranded(quickSlide: quickSlide.phase, stripDragging: stripDragging)
    }

    /// Ends what a strip gesture left set when the view that would end it went: the quick slide
    /// closes where it is, with no jump, and a strip drag puts the page back on the active tab at
    /// once, as its cancel would have (the strip that springs it back is gone). Before, the dock
    /// stayed open and covered every terminal, and the swipe kept every page from taking input.
    private func endStranded(_ stranded: StripGestureHosts.Stranded) {
        if stranded.quickSlide { quickSlide.close() }
        if stranded.stripDrag {
            stripDragging = false
            StripProbe.note { log, _ in log.cancelled() }
            endStripSwipe()
            chrome.swipeWarmed = nil
        }
    }

    /// What the dock's stills are drawn from: the pane's tabs (none unless the dock is on), the
    /// active tab (drawn outward from it) and their layout.
    private struct QuickPreviewPlan: Equatable {
        var tabs: [TabsKitTab]
        var active: TabsKitTab.ID?
        var layout: QuickSlidePreviewStore.Layout
    }

    private var quickPreviewPlan: QuickPreviewPlan {
        let on = showsStrip && theme.metrics.quickSlide == .dock
        let tabs: [TabsKitTab] = on ? stripEntries.compactMap { if case .tab(let tab) = $0 { tab } else { nil } } : []
        let still = quickSlideBand.dockStillSize
        let scale = QuickSlidePreviewBudget.scale(count: tabs.count, card: still, display: displayScale)
        return QuickPreviewPlan(tabs: tabs, active: activeID,
                                layout: .init(page: size, card: still, scale: scale, dark: colorScheme == .dark,
                                              typeSize: dynamicTypeSize))
    }

    /// No still is drawn while a quick slide, a swipe or a zoom runs, or off the page.
    private var quickPreviewsHeld: Bool {
        quickSlide.phase != .idle || chrome.swiping || zoomState.phase != .page || scenePhase != .active
    }

    private func syncQuickPreviews(_ plan: QuickPreviewPlan) {
        let page = plan.layout.page
        let scheme = colorScheme, typeSize = dynamicTypeSize, theme = theme
        let source = source
        quickSlide.previews = quickPreviews
        quickPreviews.sync(plan.tabs, active: plan.active, layout: plan.layout,
                           capturable: { source.capturesLivePage(for: $0) }) { tab in
            // The page at its full size, as the swipe's neighbours draw it; the still scales it into
            // the card (`TabsKitStill`), so nothing in it is laid out at the card's size.
            AnyView(source.card(for: tab)
                .environment(\.tabsKitCardPageSize, page)
                .environment(\.tabsKitFrozenPreview, true)
                .frame(width: page.width, height: page.height, alignment: .top)
                .clipped()
            .background(Color(uiColor: .systemBackground))
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, typeSize)
            .environment(\.tabsKitTheme, theme))
        }
    }

    /// A small live preview of a strip entry for the quick slide's callout (nil: New Tab).
    private func quickSlidePreview(_ index: Int) -> AnyView? {
        let entries = stripEntries
        guard entries.indices.contains(index), case .tab(let tab) = entries[index] else { return nil }
        let size = size
        // Drawn as the frozen stills are (`tabsKitFrozenPreview`: a terminal's frame laid out as its
        // page shows it), so the live card the dock grows with is the page it grows into.
        return AnyView(ScaledContent(pageSize: size) {
            source.card(for: tab).environment(\.tabsKitCardPageSize, size).environment(\.tabsKitFrozenPreview, true)
        })
    }

    /// The quick slide picked `entries[index]`: that tab at once (the slide already showed where
    /// it goes; paging through every tab between would be a blur), or New Tab: its chip's menu
    /// when a roll reaches the chip (`newTabIsPage`), else a new tab.
    private func quickJump(_ index: Int) {
        let entries = stripEntries
        guard entries.indices.contains(index) else { return }
        var t = Transaction()
        t.disablesAnimations = true
        switch entries[index] {
        case .tab(let tab):
            guard tab.id != activeID || parkedOnNewTab else { return }
            withTransaction(t) {
                stripTapTarget = nil
                parkedOnNewTab = false
                newTabMenuOpen = false
                if tab.id != activeID { source.activate(tab.id) }
                chrome.swipeOffset = 0
                chrome.swiping = false
                chrome.contentPaging = false
            }
        case .newTab where newTabIsPage:
            // As a roll onto the chip does: the tab on screen stays and the chip's menu opens.
            withTransaction(t) {
                stripTapTarget = nil
                chrome.swipeOffset = 0
                chrome.swiping = false
                chrome.contentPaging = false
                parkedOver = activeID
                parkedOnNewTab = true
                newTabMenuOpen = true
            }
        case .newTab:
            guard let option = source.newTabOptions.first else {
                stripRestToken += 1
                return source.newTabUnavailable()
            }
            Task {
                let id = await source.createTab(option)
                if id == nil { stripRestToken += 1 }
            }
        }
    }

    /// The entry the strip rests on: the New Tab chip while it is picked, else the active tab.
    private var stripShownID: String? { parkedOnNewTab && parkedOver == activeID ? PagedTabStrip.newTabID : activeID }

    /// A swipe past the last tab rolls onto the New Tab chip, which opens its menu
    /// (`TabsKitDevSwitch.newTabMenuKey`).
    private var newTabIsPage: Bool {
        showsStrip && TabsKitDevSwitch.isOn(newTabMenuSwitch) && !source.newTabOptions.isEmpty
    }

    /// The last tab's index in the strip (the entry before the New Tab chip).
    private var stripLastTabIndex: Int {
        stripEntries.lastIndex { !$0.isNewTab } ?? 0
    }

    /// The tabs beside the active one are live pages (`TabsKitDevSwitch.liveNeighborsKey`): only
    /// on the settled page with the strip, never while the page zooms or the grid shows.
    private var livePagesOn: Bool {
        showsStrip && zoomState.phase == .page && TabsKitDevSwitch.isOn(liveNeighborsSwitch)
    }

    /// The tabs whose live pages are mounted: the active one, and with `livePagesOn` the ones
    /// beside it and wherever the strip is or is heading (`StripLivePages`). A tab slides in as
    /// itself, already laid out at full size with its row below it, so the landing is the page
    /// as it slid in (Aziz, 2026-12-01: "the tab content shouldn't shift when i scroll to it";
    /// before, a card slid in and the live page replaced it at the landing).
    private var livePageTabs: [TabsKitTab] {
        guard let active = activeTab else { return [] }
        guard livePagesOn else { return [active] }
        let entries = stripEntries
        let index = stripActiveIndex
        let position = chrome.swiping ? CGFloat(index) - chrome.swipeOffset / max(1, size.width) : nil
        let pages = StripLivePages.indices(count: entries.count, active: index, position: position, target: stripTapTarget,
                                           sides: neighbourSides)
        let live = pages.compactMap { i -> TabsKitTab? in
            if case .tab(let tab) = entries[i] { tab } else { nil }
        }
        return live.contains { $0.id == active.id } ? live : [active] + live
    }

    /// The page layer's tabs: the live pages, and the page kept unseen while a card opened from
    /// the grid zooms in its place (`LandingPage.departing`), so the tap's frame takes no page down.
    private var pageLayerTabs: [TabsKitTab] {
        let live = livePageTabs
        guard let kept = landingPage.departing, !live.contains(where: { $0.id == kept }),
              let tab = tabs.first(where: { $0.id == kept }) else { return live }
        return live + [tab]
    }

    /// Where a live page sits in the row, from the active page (one page width per entry).
    private func livePageX(_ id: TabsKitTab.ID) -> CGFloat {
        guard livePagesOn, id != activeID, let index = stripEntries.firstIndex(where: { $0.id == id }) else { return 0 }
        return CGFloat(index - stripActiveIndex) * size.width
    }

    /// A kind picked in the New Tab chip's menu: the menu closes and the source makes the tab. The
    /// tab on screen stays as it is until the new one is active, which then slides in
    /// (`slideIntoNewTab`). A kind that asks first (a sheet) or a refusal leaves the tab on screen;
    /// the strip goes back to it if nothing opens.
    private func pickFromNewTabMenu(_ option: TabsKitNewTabOption) {
        newTabMenuOpen = false
        let from = activeID
        newTabPickedFrom = from
        StripProbe.note { log, now in log.newTabPicked(option.id, from: from, at: now) }
        Task {
            _ = await source.createTab(option)
            try? await Task.sleep(for: .seconds(12))
            if newTabPickedFrom == from, activeID == from, parkedOnNewTab { leaveNewTabPage() }
        }
    }

    /// The menu went away with no pick: the strip rolls back to the tab on screen, untouched.
    private func dismissNewTabMenu() {
        guard newTabMenuOpen else { return }
        newTabMenuOpen = false
        leaveNewTabPage()
    }

    /// The tab a picked kind made is active: the row of live pages starts where it was (the
    /// tab it was picked over in the middle) and runs the swipe spring to the new tab.
    private func slideIntoNewTab(from: TabsKitTab.ID, to: TabsKitTab.ID) {
        newTabPickedFrom = nil
        let entries = stripEntries
        guard livePagesOn, let fromIndex = entries.firstIndex(where: { $0.id == from }),
              let toIndex = entries.firstIndex(where: { $0.id == to }), fromIndex != toIndex else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            chrome.contentPaging = false
            chrome.swiping = true
            chrome.swipeOffset = CGFloat(toIndex - fromIndex) * size.width
        }
        withAnimation(theme.motion.resolve(theme.motion.swipe)) {
            chrome.swipeOffset = 0
        } completion: {
            guard stripTapTarget == nil else { return }
            endStripSwipe()
        }
    }

    /// Off the New Tab chip: its menu closes and the strip rolls back to the active tab (another
    /// tab became active, the grid is opening, or the menu was dismissed).
    private func leaveNewTabPage() {
        parkedOnNewTab = false
        parkedOver = nil
        newTabMenuOpen = false
        StripProbe.shared?.keptID = nil
    }

    /// The strip moved under the finger: the page follows it 1:1, a page width per chip.
    private func stripMoved(_ position: CGFloat) {
        guard stripTapTarget == nil else { return }
        if !chrome.swiping { StripProbe.note { log, _ in log.swipeBegan() } }
        if parkedOnNewTab, !newTabMenuOpen { leaveNewTabPage() }
        // The page never follows the strip past the last tab: rolling onto the New Tab chip
        // leaves the tab on screen where it is.
        // Nor with nothing to make: the chip's tap says why, and no blank page slides in for it.
        let page = newTabIsPage || source.newTabOptions.isEmpty ? min(position, CGFloat(stripLastTabIndex)) : position
        chrome.swipeOffset = (CGFloat(stripActiveIndex) - page) * size.width
        if !chrome.swiping { chrome.swiping = true }
        if !stripDragging { stripDragging = true }
        if chrome.contentPaging { chrome.contentPaging = false }
    }

    /// The strip is heading to `index` (a release, a tapped chip) on the swipe spring: the page
    /// runs the same spring beside it, then that tab becomes active; the active page itself
    /// springs back. New Tab makes a tab; its blank page stays until the tab opens.
    /// `animation`: a page swipe's release spring, which starts at the finger's speed (the strip's
    /// own release and a tapped chip use the swipe spring).
    private func stripReleased(_ index: Int, animation: Animation? = nil) {
        let entries = stripEntries
        // The strip's drag ends with its release, whatever it lands on.
        if stripDragging { stripDragging = false }
        // The strip's index can trail these entries by a render (a tab the Mac closed as the finger
        // lifted): the page goes back to the active tab (`StripRelease`). Returning here left the
        // swipe the drag started set, with no release left to end it.
        guard let index = StripRelease.entry(index, count: entries.count,
                                             active: entries.firstIndex(where: { $0.id == activeID })) else {
            return endStripSwipe()
        }
        // New Tab with nothing to make: the row and the page go back to the tab, and the source
        // says why. Nothing slides toward a page that never comes.
        if entries[index].isNewTab, source.newTabOptions.isEmpty {
            endStripSwipe()
            stripRestToken += 1
            source.newTabUnavailable()
            return
        }
        let active = stripActiveIndex
        StripProbe.note { log, now in log.released(at: now) }
        let toChip = newTabIsPage && entries[index].isNewTab
        stripTapTarget = index
        chrome.swiping = true
        withAnimation(theme.motion.resolve(animation ?? theme.motion.swipe)) {
            // To the New Tab chip the page stays on the tab it shows (springs back to it).
            chrome.swipeOffset = toChip ? 0 : (CGFloat(active) - CGFloat(index)) * size.width
        } completion: {
            guard stripTapTarget == index else { return }
            stripTapTarget = nil
            switch entries[index] {
            case .tab(let tab):
                StripProbe.note { log, now in
                    // Pages are mounted under their view identity (`TabsKitTab.viewID`).
                    if tab.id == activeID { log.cancelled() } else { log.landed(id: tab.viewID, at: now) }
                }
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    parkedOnNewTab = false
                    if tab.id != activeID { source.activate(tab.id) }
                    chrome.swipeOffset = 0
                    chrome.swiping = false
                    chrome.contentPaging = false
                }
                chrome.swipeWarmed = nil
            case .newTab where newTabIsPage:
                // The chip opens its menu over the tab on screen, which stays as it was; nothing
                // is built for the landing (the menu's rows are the source's options).
                StripProbe.shared?.keptID = activeTab?.viewID ?? activeID
                endStripSwipe()
                parkedOver = activeID
                parkedOnNewTab = true
                newTabMenuOpen = true
            case .newTab:
                StripProbe.note { log, now in log.landedOnNewTab(at: now) }
                // The link went during the spring: the row goes back to the tab and the tap says why.
                guard let option = source.newTabOptions.first else {
                    endStripSwipe()
                    stripRestToken += 1
                    return source.newTabUnavailable()
                }
                Task {
                    let id = await source.createTab(option)
                    endStripSwipe()
                    if id == nil { stripRestToken += 1 }
                }
            }
        }
    }

    private func endStripSwipe() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            chrome.swipeOffset = 0
            chrome.swiping = false
            chrome.contentPaging = false
        }
    }

    /// The pages beside the live one while the strip moves: the entries on either side of its
    /// position, side by side with no gap (Conductor's pages slide flat, unscaled).
    @ViewBuilder private var stripNeighbors: some View {
        let entries = stripEntries
        let active = stripActiveIndex
        let position = CGFloat(active) - chrome.swipeOffset / max(1, size.width)
        let pages = Set([Int(position.rounded(.down)), Int(position.rounded(.up))] + (stripTapTarget.map { [$0] } ?? []))
            // Live pages (`livePageTabs`) draw themselves; with the menu the page never heads to New Tab.
            .filter { entries.indices.contains($0) && $0 != stripActiveIndex
                && !(livePagesOn && !entries[$0].isNewTab)
                && !((newTabIsPage || source.newTabOptions.isEmpty) && entries[$0].isNewTab) }
            .sorted()
        ZStack(alignment: .topLeading) {
            theme.colors.pageBackground
            // Keyed by the entry's view identity, not its index: a tab added or closed while the strip
            // moves shifts the indices, and an index key would hand one tab's card to another.
            ForEach(pages.map { (index: $0, id: entries[$0].viewID) }, id: \.id) { page in
                let index = page.index
                Group {
                    if case .tab(let tab) = entries[index] {
                        ScaledContent(pageSize: size) { source.card(for: tab).environment(\.tabsKitCardPageSize, size) }
                    } else {
                        theme.colors.pageBackground
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .offset(x: CGFloat(index - active) * size.width + chrome.swipeOffset)
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    private func swipeChanged(_ dx: CGFloat) {
        if !chrome.swiping { chrome.swiping = true }
        if chrome.contentPaging { chrome.contentPaging = false }
        // No tab before the first or after the last: a drag there does not move the page.
        let index = activeIndex ?? 0
        let atFirst = index == 0, atLast = index >= tabs.count - 1
        chrome.swipeOffset = (dx > 0 && atFirst) || (dx < 0 && atLast) ? 0 : dx
        // The tab the swipe heads to starts its content now, once per direction.
        if case .tab(let tab)? = swipeNeighborTab(for: dx), chrome.swipeWarmed != tab.id {
            chrome.swipeWarmed = tab.id
            source.warmAhead(tab.id)
        }
    }

    private func swipeEnded(_ dx: CGFloat, _ predicted: CGFloat) {
        let pitch = size.width + 12
        let index = activeIndex ?? 0
        let commit = abs(predicted) > size.width * 0.35 || abs(dx) > size.width * 0.5
        var target: CGFloat = 0
        var destination: String?? = nil  // .some(nil) = a new tab
        if commit, dx < 0, index + 1 < tabs.count {
            target = -pitch
            destination = .some(tabs[index + 1].id)
        } else if commit, dx > 0, index > 0 {
            target = pitch
            destination = .some(tabs[index - 1].id)
        }
        withAnimation(theme.motion.resolve(theme.motion.swipe)) { chrome.swipeOffset = target } completion: {
            switch destination {
            case .some(.some(let id)):
                source.activate(id)
            case .some(.none):
                if let option = source.newTabOptions.first { Task { _ = await source.createTab(option) } }
            case .none:
                break
            }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                chrome.swipeOffset = 0
                chrome.swiping = false
                chrome.contentPaging = false
            }
            chrome.swipeWarmed = nil
        }
    }

    // MARK: Page swipe

    /// The page swipe's gesture, told what this screen allows and where the swipe goes.
    private var contentPagingHandlers: ContentPagingHandlers {
        ContentPagingHandlers(
            allows: { point, touch in contentPagingAllows(point, touch) },
            canBegin: { contentPagingCanBegin() },
            changed: { contentPaged($0) },
            ended: { translation, velocity in contentPageEnded(translation: translation, velocity: velocity) },
            cancelled: { contentPageCancelled() })
    }

    /// The tabs a page swipe moves through: the strip's (every pane's, in its order) without the
    /// New Tab chip, or every tab with the address bar.
    private var contentPagingPages: [TabsKitTab] {
        guard showsStrip else { return tabs }
        return stripEntries.compactMap { if case .tab(let tab) = $0 { tab } else { nil } }
    }

    /// A page swipe may start now: the switch is on, the page is settled and nothing else is
    /// moving it or covering it, and there is a tab to move to.
    private func contentPagingCanBegin() -> Bool {
        TabsKitDevSwitch.isOn(contentPagingSwitch) && zoomState.phase == .page && activeTab != nil
            && !chrome.editing && !chrome.menuOpen && !chrome.swiping && drawerChip == nil
            && quickSlide.phase == .idle && !zoomPinchActive && barSwipe == nil && stripTapTarget == nil
            && !newTabMenuOpen && !parkedOnNewTab && contentPagingPages.count > 1
    }

    /// A finger went down at `point`: not on the bar (the strip's and the bar's own drags), not in
    /// the leading edge strip (the back swipe's), not on the quick slide's rail, and where the
    /// source lets the page go.
    private func contentPagingAllows(_ point: CGPoint, _ touch: UITouch) -> Bool {
        guard contentPagingCanBegin(), let tab = activeTab else { return false }
        let m = theme.metrics
        let bar = ToolbarLayout.barInset(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom)
        if ContentPaging.onBar(y: point.y, height: size.height, barInset: bar, barAtTop: m.barEdge == .top) { return false }
        if ContentPaging.inLeadingEdge(x: point.x, width: size.width, rightToLeft: layoutDirection == .rightToLeft,
                                       reserve: m.pageSwipeEdge) { return false }
        if let quick = quickSlideContext, quick.mode == .rail, quick.geometry.railFrame.contains(point) { return false }
        let onAccessory = paging.accessoryFrames[tab.viewID]?.contains(point) ?? false
        return source.allowsContentPaging(TabsKitPagingTouch(tab: tab, location: touch.location(in: touch.window), window: touch.window,
                                                             view: touch.view, isOnAccessory: onAccessory))
    }

    /// The finger moved `dx` from where it went down: the page follows it 1:1 toward the tab
    /// beside it (rubber-banding where there is none), the strip follows the page
    /// (`stripFollow`), and the tab it heads to starts its content.
    private func contentPaged(_ dx: CGFloat) {
        if !chrome.contentPagingActive {
            // Its first move: the tabs and the one it starts on, fixed for the swipe.
            let pages = contentPagingPages
            guard !chrome.swiping, let index = pages.firstIndex(where: { $0.id == activeID }) else { return }
            paging.pages = pages
            paging.index = index
            StripProbe.note { log, _ in log.swipeBegan() }
            // In one update: the page never stops taking input for a frame.
            chrome.contentPaging = true
            chrome.swiping = true
        }
        let pages = paging.pages
        chrome.swipeOffset = ContentPaging.offset(translation: dx, index: paging.index, count: pages.count, width: size.width)
        if let next = ContentPaging.neighbour(of: paging.index, count: pages.count, translation: dx), chrome.swipeWarmed != pages[next].id {
            chrome.swipeWarmed = pages[next].id
            source.warmAhead(pages[next].id)
        }
    }

    /// The finger lifted `translation` from where it went down: on to the tab beside it, or back
    /// (`ContentPaging.target`). The page is first put where the finger lifted, which can be past its
    /// last move (UIKit delivers the lift with its own location; a busy main thread coalesces the
    /// moves before it).
    private func contentPageEnded(translation: CGFloat, velocity: CGFloat) {
        guard chrome.contentPagingActive, stripTapTarget == nil else { return }
        let pages = paging.pages
        chrome.swipeOffset = ContentPaging.offset(translation: translation, index: paging.index, count: pages.count, width: size.width)
        let target = ContentPaging.target(index: paging.index, count: pages.count, offset: chrome.swipeOffset, velocity: velocity,
                                          width: size.width)
        settleContentPage(on: pages.indices.contains(target) ? pages[target].id : activeID, velocity: velocity)
    }

    /// The system took the touch: back to the tab it started on.
    private func contentPageCancelled() {
        guard chrome.contentPagingActive, stripTapTarget == nil else { return }
        settleContentPage(on: activeID, velocity: 0)
    }

    /// Runs the page (and the strip following it) to `id` on the swipe spring, leaving the
    /// finger's speed, then makes it the active tab through the strip's own landing
    /// (`stripReleased`): the selection a strip swipe or a chip makes, so the title, the strip
    /// and the keyboard rule (`TabSwitchKeyboard`) follow as they do for those.
    private func settleContentPage(on id: TabsKitTab.ID?, velocity: CGFloat) {
        let width = size.width
        if showsStrip {
            let active = stripActiveIndex
            let target = stripEntries.firstIndex { $0.id == id } ?? active
            let end = CGFloat(active - target) * width
            stripReleased(target, animation: contentPageSpring(velocity: velocity, to: end))
            return
        }
        // The address bar: the neighbour slides in as its card (`swipeNeighbor`), a gap away.
        let index = activeIndex ?? 0
        let target = tabs.firstIndex { $0.id == id } ?? index
        let pitch = width + 12
        let end: CGFloat = target == index ? 0 : (target > index ? -pitch : pitch)
        let destination = target == index ? nil : id
        withAnimation(theme.motion.resolve(contentPageSpring(velocity: velocity, to: end))) {
            chrome.swipeOffset = end
        } completion: {
            if let destination, source.tabs.contains(where: { $0.id == destination }) { source.activate(destination) }
            endStripSwipe()
            chrome.swipeWarmed = nil
        }
    }

    /// The swipe spring (0.40 / 0.9, `TabsKitTheme.Motion.swipe`) starting at the finger's speed.
    private func contentPageSpring(velocity: CGFloat, to end: CGFloat) -> Animation {
        let unit = ContentPaging.unitVelocity(velocity: velocity, from: chrome.swipeOffset, to: end)
        guard unit > 0 else { return theme.motion.swipe }
        return .interpolatingSpring(Spring(response: 0.40, dampingRatio: 0.9), initialVelocity: unit)
    }

    /// Where the strip's row is while a page swipe moves the page: the fractional page it shows.
    private var stripFollow: CGFloat? {
        guard chrome.contentPagingActive else { return nil }
        return ContentPaging.position(index: stripActiveIndex, offset: chrome.swipeOffset, width: size.width)
    }

    /// VoiceOver's three-finger swipe: the tab beside it, as a page swipe goes there, said aloud.
    private func accessibilityPage(_ edge: Edge) {
        guard contentPagingCanBegin() else { return }
        let pages = contentPagingPages
        guard let index = pages.firstIndex(where: { $0.id == activeID }) else { return }
        let trailing: Bool? = switch edge {
        case .trailing: true
        case .leading: false
        default: nil
        }
        guard let target = ContentPaging.accessibilityTarget(trailing: trailing, index: index, count: pages.count) else { return }
        paging.pages = pages
        paging.index = index
        chrome.contentPaging = true
        chrome.swiping = true
        settleContentPage(on: pages[target].id, velocity: 0)
        let tab = pages[target]
        UIAccessibility.post(notification: .pageScrolled,
                             argument: String(localized: "\(tab.title), tab \(target + 1) of \(pages.count)",
                                              comment: "VoiceOver, after a three-finger swipe moved to another tab"))
    }

    #if DEBUG
    /// A recording's scripted page swipe (`TabsKitDemo.pageSwipe`): a finger's path of `dx` points
    /// over `duration` seconds through the handlers a real swipe calls, a frame at a time and
    /// easing out as a hand does, then let go.
    private func demoPageSwipe(_ dx: CGFloat, duration: Double) {
        guard contentPagingCanBegin() else { return }
        let frames = max(1, Int(duration * 60))
        Task { @MainActor in
            for frame in 1...frames {
                let t = Double(frame) / Double(frames)
                contentPaged(dx * CGFloat(1 - (1 - t) * (1 - t)))
                // One display frame between the finger's moves (the recording's pacing, not a wait on state).
                try? await Task.sleep(for: .milliseconds(16))
            }
            contentPageEnded(translation: dx, velocity: 0)
        }
    }
    #endif
}

/// A page swipe's bookkeeping (`ContentPaging`): a plain reference, so writing it never re-runs
/// the screen.
@MainActor
final class ContentPagingBox {
    /// The tabs the swipe moves through and the one it started on, fixed when it began.
    var pages: [TabsKitTab] = []
    var index = 0
    /// Each live tab's row above the toolbar in the screen's coordinates, by view identity.
    var accessoryFrames: [String: CGRect] = [:]
}
/// Holds back updates from the parent while the grid is hidden: two dormant
/// values compare equal, so SwiftUI keeps the grid as it was instead of
/// re-running it for every change on the page. Waking (the grid starting
/// to show) compares unequal and the grid gets the current values at once.
/// The grid's own observation (its tabs, its cards' content) still applies.
/// The grid's actions (`TabsScreen.bindOverviewActions`): a box the screen fills on every run, so the
/// grid, which runs less often, calls this run's closures.
@MainActor
final class OverviewActions {
    #if DEBUG
    /// Boxes made per source (tests): one per screen, kept across its runs, grid shown or hidden.
    static var made: [ObjectIdentifier: Int] = [:]
    #endif
    var select: (String) -> Void = { _ in }
    var close: (String) async -> Bool = { _ in false }
    var newTab: (TabsKitNewTabOption) -> Void = { _ in }
    var done: () -> Void = {}
    var closeAll: () -> Void = {}
    var scrolling: (Bool) -> Void = { _ in }
    var queueSelect: (String) -> Void = { _ in }
    var pressChanged: (String?) -> Void = { _ in }
}

/// The screen's weak hold on the grid's action box (`TabsScreen.overviewActions`). The grid's view,
/// which each run hands the box, owns it; the box's closures hold the screen, so they leave with the
/// grid and never with a state the screen itself keeps.
@MainActor
final class OverviewActionsRef {
    weak var box: OverviewActions?
}

/// Draws from the zoom's frame (`TabZoomDriver.state`, `progress`, `shown`, `chrome`, `departing`).
/// The tabs screen's body reads only the zoom's course (`ZoomCourse`); the views that move or fade
/// with a frame are built in it and placed here, so a frame runs this and not the screen.
struct ZoomFrameReader<Content: View>: View {
    let zoom: TabZoomDriver
    @ViewBuilder let content: (TabZoomDriver) -> Content

    var body: some View { content(zoom) }
}

/// The page whose flight to the grid a tapped card cut short (`TabsScreen.openWhileArriving`): its
/// tab, a still of it, and the rect the still was taken at. Read while `TabZoomDriver.departing`
/// runs; never observed (the driver's frames re-run the screen).
@MainActor
final class DepartingFlight {
    var id: String?
    var still: UIView?
    var rect: CGRect = .zero
}

/// A still of the screen (`UIView.resizableSnapshotView`), drawn at the size it was taken at.
struct StillView: UIViewRepresentable {
    let view: UIView

    final class Coordinator {
        weak var shown: UIView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.isUserInteractionEnabled = false
        host.clipsToBounds = false
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {
        // Another still (another cut-short flight): the one shown goes.
        if context.coordinator.shown !== view {
            context.coordinator.shown?.removeFromSuperview()
            host.addSubview(view)
            context.coordinator.shown = view
        }
        view.frame = CGRect(origin: .zero, size: view.bounds.size)
    }
}

/// What the grid is given besides its actions (`OverviewActions`) and the references it reads on
/// its own (the zoom, the swipes, the scroll): the grid runs again when one of these changed.
struct OverviewInputs: Equatable, Sendable {
    var source: ObjectIdentifier
    var layout: OverviewLayout
    var hiddenTabId: String?
    var departingTabId: String?
    var gridInteractive: Bool
    var swipeInteractive: Bool
    var controlsInteractive: Bool
    var pending: TabsKitNewTabOption?
    var selecting: Bool
    var isVisible: Bool
    var isSettled: Bool
    var transition: TabTransitionVariant
}

/// Holds `content` still: while `dormant` it does not run again at all; awake, only when `inputs`
/// changed (nil: on every run of its parent, as any view).
struct DormantGate<Content: View>: View, Equatable {
    let dormant: Bool
    let inputs: OverviewInputs?
    let content: Content

    init(dormant: Bool, inputs: OverviewInputs? = nil, @ViewBuilder content: () -> Content) {
        self.dormant = dormant
        self.inputs = inputs
        self.content = content()
    }

    var body: some View { content }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.dormant && rhs.dormant) || (lhs.inputs != nil && lhs.inputs == rhs.inputs)
    }
}

/// The live page's mask: all of it on the page; toward the grid (`shown`, 0 on the page, 1 on
/// the grid) it fades into the top row and the bottom bar (`OverviewLayout.pageAlpha`).
struct PageEdgeFade: View {
    var layout: OverviewLayout
    var shown: Double

    var body: some View {
        LinearGradient(stops: layout.pageFadeStops(shown: shown).map { Gradient.Stop(color: .black.opacity($0.alpha), location: $0.location) },
                       startPoint: .top, endPoint: .bottom)
    }
}
#endif
