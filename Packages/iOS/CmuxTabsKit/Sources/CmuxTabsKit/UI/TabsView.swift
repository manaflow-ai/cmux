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

    @State private var chrome = ChromeState()
    /// The keyboard height the accessory last rode, kept while the host holds it
    /// (`tabsKitHoldsKeyboard`: a navigation transition moves the whole page as one).
    @State private var heldKeyboard: CGFloat = 0
    @Environment(\.tabsKitHoldsKeyboard) private var holdsKeyboard

    /// `isShowingOverview`: optional two-way binding to the tab grid. Set it
    /// to open or close the grid with the same zoom as the tabs button; the
    /// kit sets it when the user opens or closes the grid.
    public init(source: Source, isShowingOverview: Binding<Bool>? = nil) {
        self.source = source
        self.isShowingOverview = isShowingOverview
    }

    public var body: some View {
        // The outermost reader respects the keyboard: SwiftUI changes its
        // bottom inset inside the keyboard's own animation, so the address
        // field rides exactly with the keyboard (no notification lag).
        GeometryReader { withKeyboard in
            GeometryReader { outer in
                GeometryReader { full in
                    let inset = withKeyboard.safeAreaInsets.bottom
                    let live = inset > outer.safeAreaInsets.bottom + 1 ? inset : 0
                    // Held by the host through a navigation transition: the page (and its
                    // composer) slides as drawn, whatever the keyboard reports meanwhile.
                    let keyboard = holdsKeyboard ? heldKeyboard : live
                    TabsScreen(source: source, isShowingOverview: isShowingOverview, size: full.size, safeTop: outer.safeAreaInsets.top,
                               safeBottom: outer.safeAreaInsets.bottom,
                               keyboard: chrome.editing ? keyboard : 0, chrome: chrome)
                        .environment(\.tabsAccessoryKeyboardHeight, keyboard)
                        .onChange(of: live, initial: true) { _, now in if !holdsKeyboard { heldKeyboard = now } }
                        .onChange(of: holdsKeyboard) { _, holds in if !holds { heldKeyboard = live } }
                }
                .ignoresSafeArea()
            }
            .ignoresSafeArea(.keyboard)
        }
    }
}

private extension EnvironmentValues {
    @Entry var tabsAccessoryKeyboardHeight: CGFloat = 0
}

/// Only the accessory rides the keyboard when a page field is editing.
private struct AccessoryKeyboardPadding: ViewModifier {
    @Environment(\.tabsAccessoryKeyboardHeight) private var keyboard
    let resting: CGFloat

    func body(content: Content) -> some View {
        content.padding(.bottom, keyboard > 0 ? keyboard : resting)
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
    let size: CGSize
    let safeTop: CGFloat
    let safeBottom: CGFloat
    /// Software keyboard height from the screen bottom (0 when hidden).
    let keyboard: CGFloat

    let chrome: ChromeState
    /// Bumped when the strip must go back to the active chip by itself (a New Tab that failed).
    @State private var stripRestToken = 0
    /// A tapped chip the page is sliding to.
    @State private var stripTapTarget: Int?
    /// The quick slide's gesture in flight (`TabsKitQuickSlide`).
    @State private var quickSlide = QuickSlideState()
    /// The dock's frozen previews of the active pane's tabs, kept warm (`QuickSlidePreviewStore`).
    @State private var quickPreviews = QuickSlidePreviewStore()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    /// The strip rests on the New Tab chip: the active tab stays on screen as it was, under the
    /// chip's menu (Aziz, 2026-12-02: "I prefer it to preserve the current tab").
    @State private var parkedOnNewTab = false
    /// The New Tab chip's menu is open.
    @State private var newTabMenuOpen = false
    /// A kind was picked in the menu while this tab was on screen: the tab it makes slides in
    /// from the right once it is active.
    @State private var newTabPickedFrom: TabsKitTab.ID?
    /// `TabsKitDevSwitch`: live pages beside the one on screen, and the New Tab chip's menu.
    @AppStorage(TabsKitDevSwitch.liveNeighborsKey) private var liveNeighborsSwitch = TabsKitDevSwitch.on
    @AppStorage(TabsKitDevSwitch.newTabMenuKey) private var newTabMenuSwitch = TabsKitDevSwitch.on
    /// Close All Tabs is waiting for the person's answer.
    @State private var confirmingCloseAll: CloseAllConfirmation?
    /// The page <-> grid transition (one interruptible progress value).
    @State private var zoomDriver = TabZoomDriver()
    /// Swipe-to-close offsets of the grid's cards.
    @State private var cardSwipes = CardSwipeState()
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
    /// A card tapped while the zoom headed to the grid: opened once it settles.
    @State private var queuedOpen: String?
    /// The active tab changed on the settled grid (its tab was closed): its
    /// grid card stands for it until the grid is left, so the live page
    /// never appears in the closed card's slot next to that card.
    @State private var activeChangedOnGrid = false
    /// The card a long press owns (lifted for its menu, or being dragged).
    @State private var pressedCard: String?
    /// On the settled grid the active card is drawn by the grid, not by the
    /// live page above it, whenever the grid must stack or animate it with
    /// the others: its tab changed, it is long-pressed, a card is being
    /// swiped (the flung card passed under the live page of its neighbour),
    /// or it is being closed (its removal fades and shrinks the card).
    private var gridDrawsActive: Bool {
        activeChangedOnGrid || (pressedCard != nil && pressedCard == activeID) || !cardSwipes.raisedCards.isEmpty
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
    @State private var overviewPosition = ScrollPosition(y: 0)
    @State private var menuExpanded = false
    @State private var menuContent = false
    /// The page menu's rows, built when the menu opens (CMUX-15). Built in `body`, every
    /// change the rows read (an agent chat's turns as it streams, its running state, the
    /// layout) re-ran this whole view and rebuilt the hidden menu, so the page stuttered
    /// and the menu opened late while an agent worked. A menu shows what was true when
    /// it opened, as UIKit's do.
    @State private var menuGroups: [[TabsKitMenuItem]] = []
    /// Stacks the grid lays out open (`TabsKitStack`). A stack joins once the
    /// cards after it have faded out, and leaves once its glass has shrunk
    /// back (`StackMorph`).
    @State private var openStacks: Set<String> = []
    /// Stacks the person last asked to be open: a tap mid-morph turns it around.
    @State private var wantOpenStacks: Set<String> = []
    /// Slots each opening or folding stack's glass covers (`StackMorph.reveal`).
    @State private var stackReveals: [String: CGFloat] = [:]
    /// Per morphing stack, the cards after it, faded out while they change slot.
    @State private var morphHidden: [String: Set<String>] = [:]
    @State private var morphGenerations: [String: Int] = [:]
    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.tabsKitOverviewColumns) private var overviewColumns
    @Environment(\.tabsKitStacksEnabled) private var stacksEnabled

    private var fullRect: CGRect { CGRect(origin: .zero, size: size) }
    private var tabs: [TabsKitTab] { source.tabs }
    private var activeID: String? { source.activeTabID }
    private var activeTab: TabsKitTab? { activeID.flatMap { id in tabs.first { $0.id == id } } }
    private var activeIndex: Int? { activeID.flatMap { id in tabs.firstIndex { $0.id == id } } }

    /// The grid's stacks: which tabs it shows, folded or open.
    private var stackPlan: TabStackPlan {
        guard stacksEnabled else { return TabStackPlan() }
        return TabStackPlan(ids: tabs.map(\.id), stack: { source.stack(of: $0) }, active: activeID, open: openStacks,
                     pinned: source.pinnedTabIDs)
    }
    /// The grid's cards in order: every tab, less those a folded stack hides.
    private var gridTabs: [TabsKitTab] { gridTabs(stackPlan) }
    private func gridTabs(_ plan: TabStackPlan) -> [TabsKitTab] {
        guard !plan.stacks.isEmpty else { return tabs }
        let byID = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return plan.visible.compactMap { byID[$0] }
    }
    /// The active tab's grid slot (it is always shown: a folded stack's front is the active tab).
    private var gridActiveIndex: Int? { activeID.flatMap { id in gridTabs.firstIndex { $0.id == id } } }
    /// The open or fold of a stack: one spring for its cards, its encasement and the cards it moves.
    private var stackMorph: Animation { theme.motion.resolve(.spring(response: 0.44, dampingFraction: 0.84)) }
    /// The grid's reflow (a stack's morph moves nothing: its cards fade, `StackMorph`).
    private var gridMotion: Animation { theme.motion.resolve(theme.motion.reflow) }
    /// Every card faded out for a morph.
    private var morphHiddenCards: Set<String> { morphHidden.values.reduce(into: []) { $0.formUnion($1) } }

    private var zoomState: TabZoomState { zoomDriver.state }
    /// The grid is on screen (settled, opening, closing or pinched).
    private var overviewVisible: Bool { zoomState.showsOverview }
    /// 0 = page, 1 = grid, clamped (the spring may overshoot slightly).
    private var overviewShown: Double { min(1, max(0, zoomState.progress)) }
    /// Card titles and close buttons appear over the last fifth of the way.

    /// Leading tabs the source has pinned (they sit in the pinned area).
    private var pinnedCount: Int {
        let pins = source.pinnedTabIDs
        return pins.isEmpty ? 0 : (tabs.firstIndex { !pins.contains($0.id) } ?? tabs.count)
    }

    private var overviewLayout: OverviewLayout {
        let grid = gridTabs.map(\.id)
        return OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: newTabSlot?.cardCount(in: grid) ?? grid.count,
                       pinned: pinnedCount, columns: overviewColumns)
    }

    private var toolbarLayout: ToolbarLayout {
        ToolbarLayout.make(metrics: theme.metrics, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: keyboard, bar: chrome.bar,
                           editing: chrome.editing, splitBack: activeTab?.navigation.canGoForward == true, labelWidth: 69,
                           noBack: activeTab?.features.contains(.history) != true)
    }

    // body, trackedScreen and screen split one modifier chain Swift could
    // not type-check in reasonable time (App Review gate run 45169372292).
    var body: some View {
        trackedScreen
        .onAppear {
            zoomDriver.onSettle = { phase in
                if phase == .page {
                    zoomTabId = nil
                    queuedOpen = nil
                    chrome.expand(tap: true, theme)
                }
                if phase == .overview, let id = queuedOpen {
                    queuedOpen = nil
                    if source.tabs.contains(where: { $0.id == id }) { closeOverview(selecting: id) }
                }
            }
        }
        #if DEBUG
        // Screenshot harness: use the same action and menu as a toolbar tap.
        // The single delay is bounded and cancelled when this screen disappears.
        .task {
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
        .onAppear { cardSwipes.isListed = { id in source.tabs.contains { $0.id == id } } }
        .onChange(of: zoomState.headingToOverview) { _, heading in
            if let binding = isShowingOverview, binding.wrappedValue != heading { binding.wrappedValue = heading }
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

    /// The layers with the size, phase and selection trackers.
    private var trackedScreen: some View {
        screen
        .overlay(alignment: .topLeading) { StripProbeLabel() }
        .onReceive(NotificationCenter.default.publisher(for: TabsKitStripProbe.pickNotification)) { note in
            guard StripProbe.shared != nil, let id = note.userInfo?["option"] as? String,
                  let option = source.newTabOptions.first(where: { $0.id == id }) else { return }
            pickFromNewTabMenu(option)
        }
        .onChange(of: size.width, initial: true) { _, w in zoomDriver.span = Double(w - overviewLayout.cardWidth) }
        // The dock's stills follow the pane's tabs, and are drawn only between gestures.
        .onChange(of: quickPreviewPlan, initial: true) { _, plan in syncQuickPreviews(plan) }
        .onChange(of: quickPreviewsHeld, initial: true) { _, held in quickPreviews.held = held }
        .onChange(of: overviewVisible) { _, visible in source.overviewVisibilityChanged(visible) }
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
                if let id = activeID, source.showStaticCard(for: id) { staticCardID = id }
            } else if let id = staticCardID {
                staticCardID = nil
                source.resumeLiveContent(id)
            }
        }
        // A tab that becomes active on the settled grid (the active one was
        // closed) is offered as a static card too, so it rides the reflow
        // with the other cards instead of appearing as the live page.
        .onChange(of: activeID) { old, new in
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
            if let new, zoomState.phase == .page, source.takeAddressEditingRequest(for: new) { beginEditing() }
            if zoomState.phase == .overview { activeChangedOnGrid = true }
            guard zoomState.phase == .overview, let new, new != staticCardID else { return }
            if let old, old == staticCardID { source.resumeLiveContent(old) }
            staticCardID = source.showStaticCard(for: new) ? new : nil
        }
    }

    private var screen: some View {
        let layout = toolbarLayout
        return ZStack(alignment: .topLeading) {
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

            if chrome.swiping, showsStrip {
                stripNeighbors
            } else if chrome.swiping {
                swipeNeighbor
            }

            pageLayer
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                // The grid's bottom bar stays on top of it: a page zooming into
                // a card that reaches the bar covered (+) and the count
                // (cmux-next re-audit 3 #11).
                .mask { BarCutout(bar: overviewLayout.barRect, shown: overviewShown) }

            // On the grid, and while a zoom heads there (the other cards'
            // badges fade in with their close buttons; the zooming card's
            // rides the page above until the grid settles).
            if zoomState.phase == .overview || (overviewVisible && zoomState.headingToOverview) {
                let plan = stackPlan
                if !plan.stacks.isEmpty {
                    StackBadgeLayer(stacks: plan.stacks, cardIDs: plan.visible, layout: overviewLayout, scroll: gridScroll,
                                      excluding: zoomState.phase == .overview ? nil : activeID,
                                      swipes: cardSwipes, opacity: zoomDriver.chrome.closeOpacity,
                                      topLimit: gridSafeTop + 4 + theme.metrics.overviewTopControl,
                                      interactive: zoomState.gridInteractive, hidden: morphHiddenCards, onToggle: toggleStack)
                        .animation(gridMotion, value: plan.visible)
                }
            }

            if chrome.editing {
                source.editingBackground(addressEditing)
                    .frame(width: size.width, height: size.height)
                    .transition(.opacity.animation(theme.motion.resolve(.easeInOut(duration: 0.1).delay(0.03))))
            }

            if activeTab != nil, zoomState.phase == .page, !chrome.swiping || showsStrip, !chrome.editing {
                // Above the toolbar, riding the keyboard while it is up. With live pages beside
                // the active one, each has its own, laid out with its page and sliding with it,
                // so the row a landing shows was there (and measured) before.
                ForEach(livePageTabs, id: \.viewID) { tab in
                    let isActive = tab.id == activeID
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        source.accessory(for: tab, context: contentContext(for: tab.id))
                    }
                    // A top bar leaves the bottom to the accessory: it rests on the home indicator's inset.
                    .modifier(AccessoryKeyboardPadding(resting: theme.metrics.barEdge == .top ? safeBottom
                                                       : size.height - layout.capsule.minY + 8))
                    .frame(width: size.width, height: size.height)
                    .offset(x: livePageX(tab.id) + (livePagesOn && chrome.swiping ? chrome.swipeOffset : 0))
                    .allowsHitTesting(isActive && !(livePagesOn && chrome.swiping))
                    .accessibilityHidden(!isActive)
                }
            }

            // Out of the hierarchy on the settled grid (invisible there, and
            // accessibility tools list hidden views too).
            if zoomState.phase != .overview {
            TabsToolbar(chrome: chrome, tab: activeTab, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: keyboard,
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
                        onMenu: openMenu, onTabs: openOverview, onBeginEditing: beginEditing,
                        onEndEditing: { endEditing() }, onGo: go,
                        onSwipeChanged: swipeChanged, onSwipeEnded: swipeEnded,
                        onSwipeUpChanged: swipeUpChanged, onSwipeUpEnded: swipeUpEnded,
                        onSwipeCancelled: swipeCancelled,
                        strip: showsStrip ? ToolbarStrip(entries: stripEntries, activeID: stripShownID, liveID: activeID,
                                                         newTabIsPage: newTabIsPage,
                                                         newTabMenu: newTabMenuOpen ? source.newTabOptions : nil,
                                                         onNewTabPick: pickFromNewTabMenu, onNewTabMenuDismiss: dismissNewTabMenu,
                                                         restToken: stripRestToken,
                                                         onMove: stripMoved, onRelease: stripReleased, quick: quickSlideContext) : nil)
                .opacity(1 - overviewShown)
                // Usable on the page, and while a zoom heads back to the page
                // (the tabs button then reverses it).
                .allowsHitTesting(!chrome.menuOpen && (zoomState.pageInteractive || (zoomState.phase == .animating && !zoomState.headingToOverview)))
            }

            // The quick slide over the page: its rail, scrubber, drawer or counter.
            if let quick = quickSlideContext, zoomState.phase == .page, !chrome.editing {
                QuickSlideLayer(context: quick, entries: stripEntries, activeIndex: stripShownIndex, preview: quickSlidePreview,
                                stills: quick.mode == .dock ? quickPreviews : nil)
                    .allowsHitTesting(!chrome.menuOpen)
            }

            // Kept mounted (transparent) so the droplet starts growing on
            // the first frame after the tap instead of after its first layout.
            if !overviewVisible, activeTab != nil {
                PageMenu(groups: menuGroups,
                         origin: CGRect(x: layout.capsule.minX, y: layout.capsule.minY, width: theme.metrics.control, height: theme.metrics.control),
                         capsule: layout.capsule, topLimit: safeTop + 8,
                         bottomLimit: theme.metrics.barEdge == .top ? size.height - max(keyboard, safeBottom) - 8 : nil,
                         expanded: menuExpanded, contentVisible: menuContent,
                         onDismiss: closeMenu, onSelect: { item in
                             closeMenu()
                             item.action()
                         })
                    .opacity(chrome.menuOpen ? 1 : 0)
                    .allowsHitTesting(chrome.menuOpen)
                    .accessibilityHidden(!chrome.menuOpen)
            }

            if let notice = source.notice {
                Text(notice)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.colors.label)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .padding(.horizontal, 24)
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
        .coordinateSpace(.named(TabsScreenSpace.name))
        .gesture(ZoomPinchGesture { handlePinch($0) })
    }

    /// The tab grid, kept mounted (hidden) so opening it does not pay for
    /// building it on the first animation frame.
    @ViewBuilder private var overview: some View {
        // While it is hidden it is dormant: a change on the page (the toolbar collapsing, a
        // tab's title) does not re-run it (`DormantGate`).
        let hidden = zoomState.phase == .overview ? (staticCardID == activeID || gridDrawsActive ? nil : activeID) : (zoomTabId ?? activeID)
        DormantGate(dormant: !overviewVisible, size: size) {
        let plan = stackPlan
        let grid = gridTabs(plan)
        TabOverview(source: source, tabs: grid, stacks: plan, reveals: stackReveals, morphHidden: morphHiddenCards,
                    onToggleStack: toggleStack, layout: overviewLayout, shown: overviewShown, chrome: zoomDriver.chrome, swipes: cardSwipes,
                    // On the settled grid the page layer draws the active
                    // tab's card live (the same view as the page); on the
                    // page and in the zoom it is the page itself, so its
                    // card is not built (a streaming chat's card re-rendered
                    // every token under the page).
                    hiddenTabId: hidden,
                    gridInteractive: zoomState.gridInteractive,
                    swipeInteractive: zoomState.phase == .animating && zoomState.headingToOverview,
                    controlsInteractive: overviewVisible && zoomState.headingToOverview,
                    scroll: gridScroll, position: $overviewPosition,
                    onSelect: { closeOverview(selecting: $0) },
                    onClose: { id in await closeFromGrid(id) },
                    onNewTab: newTabFromOverview,
                    onDone: { closeOverview(selecting: activeID) },
                    onCloseAll: { confirmingCloseAll = CloseAllConfirmation(ids: tabs.map(\.id)) },
                    pending: newTabSlot?.showsPlaceholder(in: grid.map(\.id)) == true ? pendingNewTab : nil,
                    onScrolling: { source.overviewScrollingChanged($0) },
                    onQueueSelect: { queuedOpen = $0 },
                    onPressChanged: { pressedCard = $0 },
                    isVisible: overviewVisible,
                    isSettled: zoomState.phase == .overview)
        }
            .equatable()
            .opacity(overviewVisible ? 1 : 0)
            .allowsHitTesting(overviewVisible)
            .accessibilityHidden(!zoomState.gridInteractive)
    }

    // MARK: Page

    /// A live page's context: the active tab's, or for a page beside it the same, not interactive.
    private func contentContext(for id: TabsKitTab.ID) -> TabsKitContentContext {
        var context = contentContext
        if id != activeID { context.isInteractive = false }
        return context
    }

    private var contentContext: TabsKitContentContext {
        let barInset = ToolbarLayout.barInset(metrics: theme.metrics, size: size, safeTop: safeTop, safeBottom: safeBottom)
        let top = theme.metrics.barEdge == .top
        let chrome = chrome, theme = theme, strip = showsStrip
        var context = TabsKitContentContext(
            pageSize: size,
            safeAreaInsets: EdgeInsets(top: top ? barInset : safeTop, leading: 0, bottom: top ? safeBottom : barInset, trailing: 0),
            isInteractive: zoomState.pageInteractive && !chrome.swiping && !chrome.editing && !chrome.menuOpen,
            isZoomGestureActive: zoomPinchActive,
            isToolbarCollapsed: chrome.bar == .collapsed,
            onScroll: { dy in
                // The strip's bar stays: Conductor's toolbar never collapses into a pill.
                if !strip { chrome.pageDragged(dy, theme) }
            })
        context.showsTabStrip = strip
        context.onBeginAddressEditing = { self.beginEditing() }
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
        // On the settled grid the rect is in the grid's content coordinates
        // and `GridFollowOffset` moves it with the scroll.
        let g = settled ? (rect: fullRect, radius: chrome.swiping && !showsStrip ? theme.metrics.screenRadius : 0)
            : phase == .overview ? (rect: activeCardContentRect.offsetBy(dx: activeID.map { cardSwipes.offset($0) } ?? 0, dy: 0),
                                    radius: overviewLayout.cardRadius) : zoomGeometry()
        let asCard = phase == .overview && staticCardID != nil && staticCardID == activeID
        let scale = size.width > 0 ? max(0.01, g.rect.width / size.width) : 1
        // The card's content anchor, moving with the zoom's scale.
        let anchor = overviewLayout.cardAnchorFraction(g.rect.width)
        let contentOffset = anchor > 0 ? anchor * (activeID.map { source.cardContentOffset(for: $0, visibleHeight: overviewLayout.cardPageHeight) } ?? 0) : 0
        let close = phase == .overview ? zoomDriver.chrome.closeOpacity
            : CardChrome.zoomCloseOpacity(progress: zoomState.progress, headingToOverview: phase == .interactive || zoomState.headingToOverview)
        ZStack(alignment: .topLeading) {
            theme.colors.pageBackground
            // The active tab's page, and with the paged strip the live pages beside it
            // (`livePageTabs`), each at its own place in the row: one view per tab, kept as the
            // active tab changes, so landing on a page moves nothing in it.
            ForEach(livePageTabs, id: \.viewID) { tab in
                let isActive = tab.id == activeID
                ZStack(alignment: .topLeading) {
                    // Held still while the zoom moves (`DormantGate`): it gets
                    // the zoom's first context (not interactive) once, instead
                    // of re-running its body on every frame of the zoom.
                    DormantGate(dormant: phase == .animating || phase == .interactive) {
                        source.content(for: tab, context: contentContext(for: tab.id))
                    }
                    .equatable()
                        .offset(y: -contentOffset)
                        .modifier(StripProbeMount(id: tab.viewID))
                    // Until the content is ready, and while a new tab grows from
                    // the screen's centre, its card stands in (a web view that
                    // was just created draws nothing for about 300 ms).
                    if !source.isContentReady(tab.id) || (newTabZoomID == tab.id && phase != .page) {
                        ScaledContent(pageSize: size) { source.card(for: tab).offset(y: -contentOffset).environment(\.tabsKitCardPageSize, size) }
                            .allowsHitTesting(false)
                            // Safari's new start page sharpens as it grows.
                            .blur(radius: newTabZoomID == tab.id && newTabZoom.blurs && phase != .page
                                  ? 8 * min(1, max(0, zoomState.progress)) : 0)
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .offset(x: livePageX(tab.id))
                .allowsHitTesting(isActive)
                .accessibilityHidden(!isActive)
            }
        }
        .frame(width: size.width, height: size.height)
        .scaleEffect(scale, anchor: .topLeading)
        .frame(width: max(1, g.rect.width), height: max(1, g.rect.height), alignment: .topLeading)
        // Live pages beside the active one draw outside its rect (`livePageTabs`).
        .clipShape(PageClip(radius: g.radius, spread: livePageTabs.count > 1 ? size.width * CGFloat(max(1, stripEntries.count)) : 0))
        .allowsHitTesting(settled && !chrome.swiping && !chrome.editing && !asCard)
        // The card's close button: it rides the zooming card's corner at full
        // size (fading in with progress) and is the active card's close
        // button on the settled grid (this layer covers that card).
        .overlay(alignment: .topTrailing) {
            // Not on a settled page: it is invisible there (opacity 0) and
            // its `accessibilityHidden` did not keep it out of the page's
            // accessibility tree (full verify 2026-10-19 D7, T-TABS-14).
            if zoomTabId != TabsScreenSpace.newTabMarker || phase == .overview, !settled, let id = activeID {
                Button {
                    if !UIAccessibility.isReduceMotionEnabled { cardSwipes.holdCountForTapClose(max(1, tabs.count)) }
                    Task { _ = await closeFromGrid(id) }
                } label: {
                    CardCloseGlyph().padding(4).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .opacity(settled ? 0 : close)
                .allowsHitTesting(phase == .overview && close > 0.5)
                .accessibilityHidden(phase != .overview)
                .accessibilityLabel("Close \(activeTab?.title ?? "")")
            }
        }
        // A stack's count badge rides the zooming card's top leading corner, as
        // the close button rides its trailing one. On the settled grid the
        // badge layer above draws it (it stays in its slot while the stack
        // opens), so this copy is gone there: an invisible one still showed in
        // the accessibility tree (fleet run 84fd97fe).
        .overlay(alignment: .topLeading) {
            if let stack = activeLeadsStack, zoomTabId != TabsScreenSpace.newTabMarker, !settled, phase != .overview, let id = activeID {
                StackCountBadge(isOpen: stack.isOpen, count: stack.members.count, title: stack.title, action: {})
                    .offset(x: StackBadgeMetrics.inset.width - StackBadgeMetrics.hitPad,
                            y: StackBadgeMetrics.inset.height - StackBadgeMetrics.hitPad)
                    .opacity(close)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .id(id)
            }
        }
        .modifier(GridFollowOffset(origin: CGPoint(x: g.rect.minX + (chrome.swiping ? chrome.swipeOffset : 0), y: g.rect.minY),
                                   scroll: phase == .overview ? gridScroll : nil))
        // Hidden under its lifted long-press preview too.
        .opacity(asCard || (phase == .overview && gridDrawsActive) || (phase == .overview && activeID != nil && cardSwipes.menuCard == activeID)
                 || (phase == .overview && activeID.map { morphHiddenCards.contains($0) } == true) ? 0
                 : phase == .overview ? (activeID.map { cardSwipes.opacity($0) } ?? 1) : 1)
        // On the settled grid this is the active card: it moves with the
        // grid's reflow (a closed tab, the lone-tab layout) instead of jumping.
        // Not while a new tab is being added: its zoom from the screen's
        // centre then started from the reflow's in-flight offset (it grew
        // from the top-left corner, re-audit kit D5).
        .animation(phase == .overview && pendingNewTab == nil && !activeChangedOnGrid
                   ? gridMotion : nil, value: gridTabs.map(\.id))
        .accessibilityHidden(!settled)
        .tabsKitStatusBarStyle(overviewVisible ? nil : activeTab?.statusBarStyle)
    }

    /// The stack whose first card is the active tab's, if any.
    private var activeLeadsStack: TabStackPlan.Stack? {
        let plan = stackPlan
        guard !plan.stacks.isEmpty, let id = activeID, let i = plan.visible.firstIndex(of: id) else { return nil }
        return plan.stack(anchoredAt: i)
    }

    /// The active tab's card in the grid's content coordinates.
    private var activeCardContentRect: CGRect {
        let index = gridActiveIndex ?? 0
        return OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: max(gridTabs.count, index + 1), pinned: pinnedCount, columns: overviewColumns).card(index)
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
        guard next < tabs.count else { return .newTab }
        return .tab(tabs[next])
    }

    // MARK: Zoom geometry

    /// The zooming tab's rect: full screen at progress 0, its card at 1,
    /// plus the pinch's free offset. The card end is read every frame, so it
    /// follows the grid's scroll offset and layout changes mid-flight.
    private func zoomGeometry() -> (rect: CGRect, radius: CGFloat) {
        let rect = zoomPath().rect(progress: zoomState.progress, offset: zoomState.offset)
        let q = min(1, max(0, CGFloat(zoomState.progress)))
        let m = theme.metrics
        return (rect, m.screenRadius + (overviewLayout.cardRadius - m.screenRadius) * q)
    }

    private func zoomPath() -> ZoomRectPath { ZoomRectPath(full: fullRect, card: zoomEndpoint()) }

    /// The zoom's card end: the card's frame in the grid's content converted
    /// to the screen through the grid's reported content origin, or the
    /// layout at the last known offset before the grid has reported.
    private func zoomEndpoint() -> CGRect {
        if let id = newTabZoomID, id == zoomTabId {
            guard newTabZoom.fromLoneSlot else { return newTabZoom.rect(in: fullRect) }
            let lone = OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: 1, columns: overviewColumns)
            return lone.zoomScaled(lone.zoomEndpoint(0, contentOrigin: gridContentOrigin, fallbackOffset: overviewScroll), shown: overviewShown)
        }
        let index: Int
        let cards = gridTabs
        if zoomTabId == TabsScreenSpace.newTabMarker {
            index = cards.count
        } else {
            index = zoomTabId.flatMap { id in cards.firstIndex { $0.id == id } } ?? (gridActiveIndex ?? 0)
        }
        let grid = OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: max(cards.count, index + 1), pinned: pinnedCount, columns: overviewColumns)
        return grid.zoomScaled(grid.zoomEndpoint(index, contentOrigin: gridContentOrigin, fallbackOffset: overviewScroll), shown: overviewShown)
    }

    // MARK: Address editing

    private var addressEditing: TabsKitAddressEditing {
        TabsKitAddressEditing(query: chrome.editText, tab: activeTab, tabs: tabs, safeTop: safeTop,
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
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        withAnimation(theme.motion.resolve(theme.motion.editEnd)) { chrome.editing = false }
    }

    private func go(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let id = activeID { source.navigate(id, to: trimmed) }
        endEditing()
    }

    // MARK: Page menu

    private func openMenu() {
        menuGroups = activeTab.map { source.pageMenu(for: $0) } ?? []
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

    // MARK: Tab grid

    /// Prepares the grid when it is about to appear from the page.
    private func prepareOverview(revealing index: Int, count: Int) {
        source.overviewWillAppear()
        // Safari: before the page shrinks into its card, the grid jumps (no
        // animation) so the card is fully on screen.
        let grid = OverviewLayout(size: size, safeTop: gridSafeTop, safeBottom: gridSafeBottom, count: count, pinned: pinnedCount, columns: overviewColumns)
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
            prepareOverview(revealing: gridActiveIndex ?? 0, count: gridTabs.count)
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
    /// immediate: a pinch-in past 0.96 within 40 ms on the page (or any
    /// pinch-in when the content is not zoomed in), a pinch-out past 1.04 on
    /// a grid card, or any pinch while a zoom is running (it grabs the zoom
    /// where it is). Otherwise the pinch belongs to the page or the grid.
    private func handlePinch(_ sample: PinchSample) {
        let session = pinchSession
        switch sample.phase {
        case .began:
            session.reset()
            session.start = sample
            session.startRect = zoomGeometry().rect
            session.startedFromOverview = zoomState.phase == .overview
            decide(sample)
        case .changed:
            if session.start == nil {
                session.start = sample
                session.startRect = zoomGeometry().rect
                session.startedFromOverview = zoomState.phase == .overview
            }
            if session.decision == .pending { decide(sample) }
            if session.decision == .engaged { track(sample) }
        case .ended:
            if session.decision == .engaged { releasePinch(sample) }
            session.reset()
            zoomPinchActive = false
        }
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
            let atMinimumZoom = activeTab?.navigation.isZoomedIn != true
            if sample.scale <= ZoomPinchSession.engageIn, atMinimumZoom || moving <= ZoomPinchSession.decisionWindow {
                zoomTabId = activeID
                prepareOverview(revealing: gridActiveIndex ?? 0, count: gridTabs.count)
                engage()
            } else if sample.scale > 1.005 || (!atMinimumZoom && moving > ZoomPinchSession.decisionWindow) {
                session.decision = .rejected
            }
        case .overview:
            guard let id = cardTab(at: start.centroid) else {
                session.decision = .rejected
                return
            }
            if sample.scale >= ZoomPinchSession.engageOut {
                // The page layer shows the active tab: make the pinched card's tab active.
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
        let toOverview = PinchTracker.releaseToOverview(progress: zoomState.progress, velocity: v.p,
                                                        startedFromOverview: pinchSession.startedFromOverview, path: zoomPath())
        zoomDriver.release(toOverview: toOverview)
    }

    /// The tab whose card is under `point` (screen coordinates).
    private func cardTab(at point: CGPoint) -> String? {
        let grid = overviewLayout
        for (i, tab) in gridTabs.enumerated()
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
            prepareOverview(revealing: gridActiveIndex ?? 0, count: gridTabs.count)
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
        let progress = zoomState.progress
        zoomDriver.updateInteraction(progress: progress, velocity: 0)
        zoomDriver.release(toOverview: BarSwipe.releaseToOverviewOnCancel(progress: progress))
    }

    /// The count badge (or the encasement) of stack `id`: opens it in place,
    /// or folds it back to its front card, without any container passing
    /// through another (`StackMorph`, `StackClearanceTests`). Opening: the
    /// cards after the stack fade out; the grid takes its open layout with
    /// them hidden; the glass grows slot by slot as they fade in at their new
    /// slots. Folding: the glass shrinks back as they fade out; the grid takes
    /// its folded layout; they fade in. A tap mid-morph turns it around from
    /// where it is.
    private func toggleStack(_ id: String) {
        guard zoomState.phase == .overview else { return }
        let generation = (morphGenerations[id] ?? 0) + 1
        morphGenerations[id] = generation
        let current = { morphGenerations[id] == generation }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let grow = reduceMotion ? Animation.easeInOut(duration: 0.2) : stackMorph
        let fade = Animation.easeOut(duration: StackMorph.fade)
        let opening = !wantOpenStacks.contains(id)
        if opening { wantOpenStacks.insert(id) } else { wantOpenStacks.remove(id) }
        let plan = stackPlan
        guard let stack = plan.stacks.first(where: { $0.id == id }) else { return }
        let n = CGFloat(stack.members.count)
        var instant = Transaction()
        instant.disablesAnimations = true
        let settle = { if current() { withTransaction(instant) { stackReveals[id] = nil } } }

        if opening {
            if openStacks.contains(id) {
                // Folding, turned around: the glass grows back, the cards after it return where they are.
                withAnimation(grow) { stackReveals[id] = n; morphHidden[id] = nil } completion: { settle() }
                return
            }
            withAnimation(fade) { morphHidden[id] = StackMorph.movers(plan, stack: id) } completion: {
                guard current() else { return }
                // The open layout, with the cards after the stack still hidden and its glass on one slot.
                withTransaction(instant) {
                    stackReveals[id] = 1
                    openStacks.insert(id)
                }
                DispatchQueue.main.async {
                    guard current() else { return }
                    withAnimation(grow) { stackReveals[id] = n; morphHidden[id] = nil } completion: { settle() }
                }
            }
            return
        }
        guard openStacks.contains(id) else {
            // Opening, turned around before the glass grew: the cards come back where they are.
            withAnimation(fade) { morphHidden[id] = nil }
            return
        }
        let shrink = {
            withAnimation(grow) { stackReveals[id] = 1; morphHidden[id] = StackMorph.movers(plan, stack: id) } completion: {
                guard current() else { return }
                withTransaction(instant) {
                    openStacks.remove(id)
                    stackReveals[id] = nil
                }
                DispatchQueue.main.async {
                    guard current() else { return }
                    withAnimation(fade) { morphHidden[id] = nil }
                }
            }
        }
        if stackReveals[id] == nil {
            // From rest: the tabs' reveal starts at n, so it is set before the shrink animates it.
            withTransaction(instant) { stackReveals[id] = n }
            DispatchQueue.main.async { if current() { shrink() } }
        } else {
            shrink()
        }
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

    /// The top bar shows the paged strip of the active tab's pane (`TabsKitToolbarStyle.pagedTabs`).
    private var showsStrip: Bool {
        theme.metrics.toolbarStyle == .pagedTabs && theme.metrics.barEdge == .top && activeTab != nil
    }

    /// The strip's pages: the active tab's pane's tabs, then New Tab when the source can make one.
    private var stripEntries: [StripEntry] {
        guard let id = activeID else { return [] }
        var entries = source.stripTabs(for: id).map(StripEntry.tab)
        if !entries.contains(where: { $0.id == id }), let tab = activeTab { entries = [.tab(tab)] }
        if !source.newTabOptions.isEmpty { entries.append(.newTab) }
        return entries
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
        let geometry = QuickSlideGeometry(size: size, strip: layout.stripFrame(metrics: theme.metrics), count: stripEntries.count,
                                          // The rail stops above the composer and the terminal's key row.
                                          railBottom: bottom - 96, dropBottom: bottom - 12)
        return QuickSlideContext(mode: mode, state: quickSlide, geometry: geometry, onJump: quickJump)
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
        let card = QuickSlideGeometry.dockCardSize(screen: size)
        let scale = QuickSlidePreviewBudget.scale(count: tabs.count, card: card, display: displayScale)
        return QuickPreviewPlan(tabs: tabs, active: activeID,
                                layout: .init(page: size, card: card, scale: scale, dark: colorScheme == .dark,
                                              typeSize: dynamicTypeSize))
    }

    /// No still is drawn while a quick slide, a swipe or a zoom runs, or off the page.
    private var quickPreviewsHeld: Bool {
        quickSlide.phase != .idle || chrome.swiping || zoomState.phase != .page || scenePhase != .active
    }

    private func syncQuickPreviews(_ plan: QuickPreviewPlan) {
        let page = plan.layout.page, card = plan.layout.card
        let scheme = colorScheme, typeSize = dynamicTypeSize, theme = theme
        let source = source
        quickSlide.previews = quickPreviews
        quickPreviews.sync(plan.tabs, active: plan.active, layout: plan.layout) { tab in
            // The page at its full size scaled into the card, as the swipe's neighbours draw it. The
            // scale is fixed here, not read from a `GeometryReader` (`ScaledContent`): drawn off
            // screen that way, agent and terminal stills came out one flat colour (fleet run
            // dc5753fe, 2026-12-03).
            let scale = page.width > 0 ? card.width / page.width : 1
            return AnyView(source.card(for: tab)
                .environment(\.tabsKitCardPageSize, page)
                .environment(\.tabsKitFrozenPreview, true)
                .frame(width: page.width, height: page.height, alignment: .top)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: card.width, height: card.height, alignment: .topLeading)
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
        return AnyView(ScaledContent(pageSize: size) { source.card(for: tab).environment(\.tabsKitCardPageSize, size) })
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
            }
        case .newTab where newTabIsPage:
            // As a roll onto the chip does: the tab on screen stays and the chip's menu opens. Not in
            // the no-animation transaction: the strip glides to the chip and opens the menu when it
            // arrives (`PagedTabStrip.toNewTab`).
            withTransaction(t) {
                stripTapTarget = nil
                chrome.swipeOffset = 0
                chrome.swiping = false
            }
            parkedOnNewTab = true
            newTabMenuOpen = true
        case .newTab:
            guard let option = source.newTabOptions.first else { return }
            Task {
                let id = await source.createTab(option)
                if id == nil { stripRestToken += 1 }
            }
        }
    }

    /// The entry the strip rests on: the New Tab chip while it is picked, else the active tab.
    private var stripShownID: String? { parkedOnNewTab ? PagedTabStrip.newTabID : activeID }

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
        let pages = StripLivePages.indices(count: entries.count, active: index, position: position, target: stripTapTarget)
        let live = pages.compactMap { i -> TabsKitTab? in
            if case .tab(let tab) = entries[i] { tab } else { nil }
        }
        return live.contains { $0.id == active.id } ? live : [active] + live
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
        let page = newTabIsPage ? min(position, CGFloat(stripLastTabIndex)) : position
        chrome.swipeOffset = (CGFloat(stripActiveIndex) - page) * size.width
        if !chrome.swiping { chrome.swiping = true }
    }

    /// The strip is heading to `index` (a release, a tapped chip) on the swipe spring: the page
    /// runs the same spring beside it, then that tab becomes active; the active page itself
    /// springs back. New Tab makes a tab; its blank page stays until the tab opens.
    private func stripReleased(_ index: Int) {
        let entries = stripEntries
        guard entries.indices.contains(index) else { return }
        let active = stripActiveIndex
        StripProbe.note { log, now in log.released(at: now) }
        let toChip = newTabIsPage && entries[index].isNewTab
        stripTapTarget = index
        chrome.swiping = true
        withAnimation(theme.motion.resolve(theme.motion.swipe)) {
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
                }
            case .newTab where newTabIsPage:
                // The chip opens its menu over the tab on screen, which stays as it was; nothing
                // is built for the landing (the menu's rows are the source's options).
                StripProbe.shared?.keptID = activeTab?.viewID ?? activeID
                endStripSwipe()
                parkedOnNewTab = true
                newTabMenuOpen = true
            case .newTab:
                StripProbe.note { log, now in log.landedOnNewTab(at: now) }
                guard let option = source.newTabOptions.first else { return endStripSwipe() }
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
                && !(livePagesOn && !entries[$0].isNewTab) && !(newTabIsPage && entries[$0].isNewTab) }
            .sorted()
        ZStack(alignment: .topLeading) {
            theme.colors.pageBackground
            ForEach(pages, id: \.self) { index in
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
            }
            chrome.swipeWarmed = nil
        }
    }
}
/// Holds back updates from the parent while the grid is hidden: two dormant
/// values compare equal, so SwiftUI keeps the grid as it was instead of
/// re-running it for every change on the page. Waking (the grid starting
/// to show) compares unequal and the grid gets the current values at once.
/// The grid's own observation (its tabs, its cards' content) still applies.
struct DormantGate<Content: View>: View, Equatable {
    let dormant: Bool
    /// The size the content is laid out at. While dormant the body does not
    /// run again, so the content keeps the size it last had: a rotation with
    /// the grid hidden no longer lays the whole grid out again at the new
    /// size in the turn's main-thread pass (ios-rotate, optimum ledger row
    /// 8); it takes the new size as it wakes, before it shows.
    /// None: the content takes whatever it is offered.
    var size: CGSize?
    @ViewBuilder let content: Content

    init(dormant: Bool, size: CGSize? = nil, @ViewBuilder content: () -> Content) {
        self.dormant = dormant
        self.size = size
        self.content = content()
    }

    @ViewBuilder var body: some View {
        if let size {
            content.frame(width: size.width, height: size.height, alignment: .topLeading)
        } else {
            content
        }
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.dormant && rhs.dormant }
}

/// A mask showing everything but the grid's bottom bar, as far as the
/// bar's controls have faded in (`shown`, 0 on the page, 1 on the grid).
struct BarCutout: View {
    var bar: CGRect
    var shown: Double

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
            Rectangle()
                .frame(width: bar.width, height: bar.height + 16)
                .offset(x: bar.minX, y: bar.minY - 8)
                .opacity(min(1, max(0, shown)))
                .blendMode(.destinationOut)
        }
        .compositingGroup()
    }
}
#endif
