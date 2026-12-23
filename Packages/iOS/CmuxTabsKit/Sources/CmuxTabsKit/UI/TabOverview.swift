#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import UIKit

/// The tabs screen's coordinate space (zoom rects and card frames).
struct TabsScreenSpace {
    static let name = "cmux.tabskit.screen"
    /// `zoomTabId` of a tab being created with (+) before it exists.
    static let newTabMarker = "\u{0}new"
    private init() {}
}

/// Content laid out at the full page size and scaled to this view's width,
/// top aligned and clipped. Cards, the zooming tab and the live page all
/// show the same layout, so a zoom is one rect over one layout.
struct ScaledContent<Content: View>: View {
    var pageSize: CGSize
    /// The part of the page's width shown across this view (`OverviewLayout.shownMinX`,
    /// `shownWidth`): the whole page unless a card shows its band.
    var shownMinX: CGFloat = 0
    var shownWidth: CGFloat? = nil
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { geo in
            let across = shownWidth ?? pageSize.width
            let scale = across > 0 ? geo.size.width / across : 1
            content
                .frame(width: pageSize.width, height: pageSize.height, alignment: .top)
                .scaleEffect(scale, anchor: .topLeading)
                .offset(x: -shownMinX * scale)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .clipped()
        }
        .allowsHitTesting(false)
    }
}

/// A bar's band over the grid's scroll view (`safeAreaBar`): empty and untouchable, it only
/// tells the scroll view where its edge effect goes; the grid's controls are drawn above it.
struct EdgeBand: View {
    var height: CGFloat
    /// The top band carries the stand-in element (`EdgeBandElement`); the bottom one stays empty, as
    /// before (its edge is `BottomEdgeFade`, Aziz 2026-12-06: only the top edge changes).
    var element = true
    var body: some View {
        Group {
            if element { EdgeBandElement() } else { Color.clear }
        }
        .frame(height: max(0, height)).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The grid's fade into the bottom bar: clear `lead` points above the bar's band, then the
/// grid's own background, three quarters at the bar's controls and whole at the screen's edge.
/// Drawn by hand, as before (Aziz, 2026-12-06: "i only care about the scroll edge effect from the
/// top"; iOS 27.2 also draws no bottom scroll edge for this band). Listed in
/// `scripts/cmux-next/native-scroll-edges-baseline.tsv` with this reason.
struct BottomEdgeFade: View {
    static let lead: CGFloat = 24
    var color: Color
    var height: CGFloat
    var body: some View {
        LinearGradient(stops: [.init(color: color.opacity(0), location: 0),
                               .init(color: color.opacity(0.75), location: height > 0 ? min(1, Self.lead * 2 / height) : 0),
                               .init(color: color, location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .frame(height: max(0, height))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The bar's stand-in element: a label that draws nothing, spanning the band. UIKit shapes a scroll
/// edge effect to the elements in its container ("labels, images, glass views, and controls",
/// UIScrollEdgeElementContainerInteraction.h); the bar's own glass controls cannot sit in it (they
/// would scale and blur with the grid). So the top band carries this element and its edge is the
/// system's (`TopBarEdgeShelf` does the same in UIKit), with no fade drawn by hand (Aziz, 2026-12-05).
private struct EdgeBandElement: UIViewRepresentable {
    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        // A space: the label draws nothing.
        label.text = " "
        label.isAccessibilityElement = false
        label.isUserInteractionEnabled = false
        return label
    }

    func updateUIView(_ uiView: UILabel, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
}

/// The card's close button: a 22 pt circle with a 9.5 pt semibold cross,
/// 4 pt from the card's top and trailing edges (device screenshot: 66 px
/// circle, 12 px insets at 3x; `OverviewLayout.closeInset`). The zoom draws
/// the same glyph on the moving card.
struct CardCloseGlyph: View {
    @Environment(\.tabsKitTheme) private var theme
    var body: some View {
        Image(systemName: "xmark")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(theme.colors.cardCloseGlyph)
            .frame(width: theme.metrics.cardClose, height: theme.metrics.cardClose)
            .background(theme.colors.cardCloseFill, in: .circle)
    }
}

/// One tab card: the card content with rounded corners, close button, title row.
struct TabCard<Content: View>: View {
    var title: String
    var systemImage: String
    var pageSize: CGSize
    /// The part of the page's width the card shows (`OverviewLayout.shownMinX`, `shownWidth`).
    var shownMinX: CGFloat = 0
    var shownWidth: CGFloat? = nil
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat
    /// The close button's distance from the card's top and trailing edges (`OverviewLayout.closeInset`).
    var closeInset: CGFloat = OverviewLayout.closeInset
    var showsClose: Bool
    /// Select Tabs: whether the card is selected (nil outside the mode). The card's element then
    /// says so and its action toggles it (`onOpen`); it offers no Open or Close.
    var selected: Bool? = nil
    /// Close buttons and title rows (`CardChrome`), read by the card's title row and close button
    /// alone: the chrome changes on every frame of its fade, and only those two views draw it.
    var chrome: CardChromeSource
    /// The zoom draws this card's content and close button; its title row
    /// stays here and fades in with the others.
    var contentHidden = false
    var onOpen: () -> Void = {}
    var onClose: () -> Void
    @ViewBuilder var content: Content

    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        let m = theme.metrics
        VStack(spacing: 0) {
            // A hidden card's content is not built: the zooming page (or the
            // live page on its card) draws it, and a hidden chat card kept
            // re-rendering every streamed token under the page.
            ZStack {
                if !contentHidden {
                    ScaledContent(pageSize: pageSize, shownMinX: shownMinX, shownWidth: shownWidth) {
                        content.environment(\.tabsKitCardPageSize, pageSize)
                    }
                }
            }
                .frame(width: width, height: height)
                .clipShape(.rect(cornerRadius: radius, style: .continuous))
                // A stretchable shadow image: `.shadow` on the clipped card
                // cost an offscreen pass per card on every scroll frame.
                .background { CardShadow(radius: radius) }
                .opacity(contentHidden ? 0 : 1)
            CardTitleRow(title: title, systemImage: systemImage, width: width, height: m.titleRow, chrome: chrome)
        }
        .frame(width: width, alignment: .top)
        // One element per card, framed to the card and its title row, with
        // Open and Close actions (no nested images or buttons).
        .accessibilityRepresentation {
            // On iPad the card's interaction view owns this label and its actions.
            if UIDevice.current.userInterfaceIdiom == .pad {
            } else if let selected {
                Button("\(title), tab", action: onOpen)
                    .accessibilityValue(selected ? "Selected" : "Not Selected")
                    .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                Button("\(title), tab", action: onOpen)
                    .accessibilityAction(named: "Open", onOpen)
                    .accessibilityAction(named: "Close", onClose)
            }
        }
        // The close button is its own "Close" element after the card, as
        // Safari's (it was folded into the card's element).
        .overlay(alignment: .topTrailing) {
            if showsClose {
                CardCloseButton(title: title, closeInset: closeInset, contentHidden: contentHidden, chrome: chrome, onClose: onClose)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Where the grid's cards read their close buttons' and title rows' fade (`CardChrome`): the zoom's
/// driver, read only by `CardTitleRow` and `CardCloseButton`, so a frame of the fade re-runs those
/// small views and not every card (with its content) on the grid.
@MainActor
protocol CardChromeSource: AnyObject {
    var chrome: CardChrome { get }
}

extension TabZoomDriver: CardChromeSource {}

/// A card's title row, fading in with the chrome's title channel.
struct CardTitleRow: View {
    var title: String
    var systemImage: String
    var width: CGFloat
    var height: CGFloat
    var chrome: CardChromeSource

    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        let c = chrome.chrome
        HStack(spacing: 6) {
            Image(tabsSymbol: systemImage).font(.system(size: 14))
                .foregroundStyle(theme.colors.secondaryLabel)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.colors.label)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(width: width, height: height)
        .padding(.top, 2)
        .offset(y: c.titleOffset)
        .opacity(c.titleOpacity)
    }
}

/// A card's close button, fading in with the chrome's close channel.
struct CardCloseButton: View {
    var title: String
    var closeInset: CGFloat
    var contentHidden: Bool
    var chrome: CardChromeSource
    var onClose: () -> Void

    var body: some View {
        let closeOpacity = chrome.chrome.closeOpacity
        Button(action: onClose) {
            CardCloseGlyph()
                .padding(OverviewLayout.closeInset)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // Past Safari's 4 pt (a rounder corner), the button moves in, its hit area the same.
        .padding([.top, .trailing], closeInset - OverviewLayout.closeInset)
        .opacity(closeOpacity * (contentHidden ? 0 : 1))
        .allowsHitTesting(closeOpacity > 0.5 && !contentHidden)
        .accessibilityLabel("Close")
        .accessibilityHint(Text("Closes \(title)"))
        // Named on the button itself, not through its glyph's symbol: the glyph's name reached the
        // button only when the whole card ran again after the grid arrived. A card drawn during
        // the zoom (only its close button runs as the chrome fades in, `GridCardView`) came out
        // as a bare "Close" with the glyph a separate element, and UI tests that find a card by
        // its close button found none (TabGridEdgesUITests, TabPreviewStillsUITests).
        .accessibilityIdentifier("xmark")
        .accessibilityHidden(closeOpacity < 0.5)
        .accessibilitySortPriority(-1)
    }
}

/// The grid's settle (`TabTransitionVariant.gridScale`, `gridBlur`), read from the zoom on every
/// frame here, around the grid built once: the grid's own body does not run for a frame of the zoom.
struct GridZoomEffect<Content: View>: View {
    var zoom: TabZoomDriver
    var transition: TabTransitionVariant
    @ViewBuilder var content: Content

    var body: some View {
        let shown = zoom.shown
        content
            .scaleEffect(transition.gridScale(shown: shown))
            .blur(radius: transition.gridBlur(shown: shown))
    }
}

/// The grid's controls, fading with the zoom (`shown`). Glass ignores inherited opacity, so the
/// hidden controls are parked off screen instead of fading: building their glass in the zoom's
/// first frames made those frames late. They leave the hierarchy only on a settled page (no zoom
/// heading to the grid): parked there, `accessibilityHidden` did not keep controls drawn in glass
/// or as menus out of the page's accessibility tree (full verify 2026-10-19 D7, T-TABS-14: "More",
/// "New", "Done").
struct GridControlsLayer<Top: View, Bottom: View>: View {
    var zoom: TabZoomDriver
    /// Kept in the hierarchy while parked (a zoom heading to the grid, or the grid taking touches).
    var kept: Bool
    var topInteractive: Bool
    var bottomInteractive: Bool
    var parkedOffset: CGFloat
    @ViewBuilder var top: Top
    @ViewBuilder var bottom: Bottom

    var body: some View {
        let shown = zoom.shown
        let parked = shown <= 0
        if !parked || kept {
            Group {
                top
                    .opacity(shown)
                    .allowsHitTesting(topInteractive)
                bottom
                    .opacity(shown)
                    .allowsHitTesting(bottomInteractive)
            }
            .offset(y: parked ? parkedOffset : 0)
            .accessibilityHidden(parked)
        }
    }
}

/// Tab overview: wallpaper, 2-column grid, top controls and the bottom bar
/// (+, "N Tabs", Done).
struct TabOverview<Source: TabsDataSource>: View {
    var source: Source
    /// Select Tabs mode, owned by the screen: while it is on the grid draws every card, the open
    /// tab's too (`TabsScreen.gridDrawsActive`), so each has the same mark and none a close button.
    @Binding var selecting: Bool
    var layout: OverviewLayout
    /// The zoom: how far the grid shows (0 on the page, 1 at rest) and the cards' chrome, read only
    /// by the views that draw them (`GridZoomEffect`, `GridControlsLayer`, `CardTitleRow`,
    /// `CardCloseButton`). Passed as values, every frame of the zoom re-ran this body and every
    /// built card's (with its content: a streaming chat's card re-rendered each frame).
    var zoom: TabZoomDriver
    /// Swipe-to-close offsets (shared with the live page layer).
    var swipes: CardSwipeState
    /// Card hidden while the zooming page stands in for it.
    var hiddenTabId: String?
    /// Card hidden while a cut-short flight's still lands on it (`TabZoomDriver.departing`).
    var departingTabId: String?
    /// Cards take taps (the grid is settled).
    var gridInteractive: Bool
    /// Cards take swipes (settled, or a zoom heading to the grid: Safari
    /// closes a card swiped during the zoom-out). Taps wait for the grid.
    var swipeInteractive = false
    /// The bottom bar takes taps (settled, or a zoom heading here: Done reverses it).
    var controlsInteractive: Bool
    /// Scroll offset and content origin, written on every scroll frame
    /// (never read by this body, so scrolling does not rebuild the cards).
    var scroll: GridScrollTracker
    @Binding var position: ScrollPosition
    var onSelect: (String) -> Void
    /// Closes the card's tab; false when refused (it stays).
    var onClose: (String) async -> Bool
    var onNewTab: (TabsKitNewTabOption) -> Void
    var onDone: () -> Void
    var onCloseAll: () -> Void
    /// A tab being created with (+): its card is already in the grid (at
    /// index tabs.count) so the zoom can land on its real frame.
    var pending: TabsKitNewTabOption?
    /// The grid started (true) or stopped (false) scrolling.
    var onScrolling: (Bool) -> Void = { _ in }
    /// A card tapped during the zoom to the grid (open it once settled).
    var onQueueSelect: (String) -> Void = { _ in }
    /// The card a long press owns changed (nil when released).
    var onPressChanged: (String?) -> Void = { _ in }

    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.tabsKitLeadingCorner) private var leadingCorner
    /// A card dragged from its lifted context-menu preview to another slot.
    @State private var dragging: String?
    /// What Select Tabs has selected.
    @State private var selection = TabSelection()
    /// What the grid's menus do ((+) New, Select Tabs' Close and More, More's Close All Tabs): kept
    /// for the grid's life and set again on each run, so those menus are their own views with no
    /// closure field, equal from one run of the grid to the next (`OverviewNewTabMenu`).
    @State private var menuActions = MenuActions<OverviewMenuAction>()
    /// Which cards are in the tree (`CardResidency`).
    @State private var residency = CardResidency()
    /// The grid as of its last run, for its cards' actions: a card is not run again when only
    /// the grid's flags changed (`GridCardView`), so its actions read them here when they run.
    @State private var live = GridCardLive<Source>()
    /// The grid is on screen (opening, shown or closing).
    var isVisible = true
    /// The grid is at rest (no zoom running): cards off screen are built
    /// ahead only then, so the zoom's frames build nothing but what it shows.
    var isSettled = true
    /// The settle animation's scale and blur (`TabTransitionVariant`).
    var transition: TabTransitionVariant = .safari

    /// The bars' bands (`OverviewLayout.topEdgeBand`, `bottomEdgeBand`).
    private var edges: (top: CGFloat, bottom: CGFloat) { (layout.topEdgeBand, layout.bottomEdgeBand) }

    var body: some View {
        let tabs = source.tabs
        bindMenuActions()
        if live.diagGone { DebugLive.count("gridBodyAfterDisappear") }
        live.grid = self
        return ZStack(alignment: .topLeading) {
            LinearGradient(colors: [theme.colors.overviewTop, theme.colors.overviewBottom], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            GridZoomEffect(zoom: zoom, transition: transition) {
            ScrollView(.vertical) {
                ZStack(alignment: .topLeading) {
                    Color.clear.frame(width: layout.size.width, height: layout.contentHeight)
                    // The listed cards, then any swiped card still flying off
                    // after its tab left the list (the same view keeps going).
                    ForEach(gridCards(), id: \.tab.id) { card in gridCardView(card) }
                    if let pending {
                        let r = layout.card(tabs.count)
                        TabCard(title: pending.title, systemImage: pending.systemImage, pageSize: layout.size,
                                shownMinX: layout.shownMinX, shownWidth: layout.shownWidth, width: r.width, height: r.height,
                                radius: layout.cardRadius, showsClose: false, chrome: zoom, onClose: {}) {
                            theme.colors.pageBackground
                        }
                        .offset(x: r.minX, y: r.minY)
                        .zIndex(Double(tabs.count))
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: layout.size.width, height: layout.contentHeight, alignment: .topLeading)
                // The grid reflows when a tab leaves (the data source removes
                // it once its close succeeded).
                .animation(reflowAnimation, value: tabs.map(\.id))
                // Long press, then drag from the lifted preview: the card moves
                // to the slot under the finger (Safari).
                .onDrop(of: [.text], delegate: CardReorderDrop(layout: layout, ids: tabs.map(\.id), pinned: layout.pinned,
                                                            canMove: source.supportsReordering, dragging: $dragging,
                                                            move: { source.moveTab($0, to: $1) }))
                .onChange(of: tabs.map(\.id)) { _, ids in
                    // A fling's count is the list's now.
                    if swipes.reflowCue == 0, swipes.countHold == max(1, ids.count) { swipes.countHold = nil }
                    if let d = dragging, !ids.contains(d) { dragging = nil }
                    selection.retain(ids)
                }
                .onChange(of: gridInteractive) { _, interactive in
                    dragging = nil
                    if !interactive { endSelecting() }
                }
                .onChange(of: dragging) { _, owner in onPressChanged(owner) }
                // The bars' bands are the scroll view's insets (`safeAreaBar` below, for the
                // system's scroll edge effect); the content is drawn where the full-screen grid
                // lays it out, so every card keeps its place and the grid scrolls as far.
                .offset(y: -edges.top)
                .frame(width: layout.size.width, height: max(0, layout.contentHeight - edges.top - edges.bottom), alignment: .topLeading)
            }
            .scrollPosition($position)
            // The content's place comes from the scroll view's own offset,
            // not a frame read under the grid's zoom scale (`GridScrollTracker`).
            // The top bar's inset is drawn over (the content is moved up by it), so it does not
            // move the content's screen origin.
            .onScrollGeometryChange(for: GridScrollTracker.Reading.self, of: { [edges] geometry in
                GridScrollTracker.Reading(offset: geometry.contentOffset.y + geometry.contentInsets.top,
                                          insetTop: geometry.contentInsets.top - edges.top, offsetX: geometry.contentOffset.x)
            }) { [scroll, residency] _, reading in
                scroll.apply(reading)
                // Builds and releases cards as they near or leave the
                // screen, without re-running this body.
                residency.scrolled(to: reading.offset)
            }
            .onScrollPhaseChange { _, phase in
                residency.setScrolling(phase.isScrolling)
                // A card's touch-down warmed it; the touch became a drag (`.interacting`; `.tracking` is a
                // touch not yet scrolling, which may still be a tap), so that tab is not opening.
                if phase == .interacting { source.letGoWarmAhead() }
                onScrolling(phase.isScrolling)
            }
            .scrollIndicators(.hidden)
            // Safari's edges: the cards scroll under the status bar and the top row, and under
            // the bottom bar, and soften there instead of staying sharp to the screen's edge
            // (Aziz, 2026-12-05: "The safari grid is affected by top and bottom boundaries"; a
            // drawn band stopped at the top row and the bottom bar had none). The bars are the
            // bands the controls sit in, the top one holding only a stand-in element (`EdgeBand`): the
            // controls are drawn above the grid. At the top the system's soft scroll edge does it.
            .cmuxTabsSafeAreaBar(edge: .top, spacing: 0) { EdgeBand(height: edges.top) }
            .cmuxTabsSafeAreaBar(edge: .bottom, spacing: 0) { EdgeBand(height: edges.bottom, element: false) }
            .cmuxTabsScrollEdgeEffect(.soft, for: .vertical)
            .ignoresSafeArea()
            // At the bottom the grid fades into its own background under the controls
            // (`BottomEdgeFade`: iOS 27.2 draws no edge there).
            .overlay(alignment: .bottom) {
                BottomEdgeFade(color: theme.colors.overviewBottom, height: edges.bottom + BottomEdgeFade.lead)
                    .ignoresSafeArea()
            }
            }
            .allowsHitTesting(gridInteractive || swipeInteractive)

            // Parked off screen while hidden (`GridControlsLayer`).
            GridControlsLayer(zoom: zoom, kept: controlsInteractive || swipeInteractive || gridInteractive,
                              topInteractive: gridInteractive, bottomInteractive: controlsInteractive,
                              parkedOffset: layout.size.height * 2) {
                // A host bar draws the grid's More as its own item (`TabsView`'s overviewRequest).
                if selecting { selectControls } else if !(theme.metrics.hostBar && theme.metrics.barEdge == .top) { topControls }
            } bottom: {
                // Safari's bottom bar, (+), "N Tabs" and Done, in every toolbar placement (Aziz,
                // 2026-12-04: "the position of the + shouldn't have been changed; it should remain
                // in the bottom left"; "there was an N tabs label and checkmark").
                bottomBar(count: tabs.count)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .onChange(of: ResidencyInputs(ids: tabs.map(\.id), layout: layout), initial: true) { _, inputs in
            residency.update(ids: inputs.ids, layout: inputs.layout)
        }
        .onChange(of: isVisible, initial: true) { _, visible in residency.setVisible(visible) }
        .onChange(of: isSettled, initial: true) { _, settled in residency.setSettled(settled) }
        // The grid can go while selecting (a tab opened from elsewhere): the header comes back.
        // `live` lets its copy of the grid go (it holds the source), and takes it again on return.
        .onDisappear { [live] in
            endSelecting()
            live.grid = nil
            live.diagGone = true
            DebugLive.count("gridDisappear")
        }
        // The grid rests (settled, still for a few frames, nothing left to build):
        // the source may draw costly cards now, never in a frame the grid
        // itself needs.
        .onAppear { [residency, source, live] in
            residency.idleSink = { [weak source] idle in source?.overviewIdleChanged(idle) }
            if live.grid == nil { live.grid = self }
            live.diagGone = false
            DebugLive.count("gridAppear")
        }
    }

    private struct ResidencyInputs: Equatable {
        var ids: [String]
        var layout: OverviewLayout
    }

    /// Safari's card menu: the source's groups (Copy Link, Duplicate Tab...),
    /// then Close Tab and Close Other Tabs.
    private struct GridCard {
        let tab: TabsKitTab
        let index: Int
        let departed: DepartingCard?
    }

    /// The listed cards (each in the tree only while `CardResidency` has
    /// it built), then cards still flying off after a swipe.
    private func gridCards() -> [GridCard] {
        let tabs = source.tabs
        var cards = tabs.enumerated().map { GridCard(tab: $0.element, index: $0.offset, departed: nil) }
        let listed = Set(tabs.map(\.id))
        for d in swipes.departing where !listed.contains(d.id) {
            cards.append(GridCard(tab: d.tab, index: tabs.count, departed: d))
        }
        return cards
    }

    /// What one card draws besides what it observes on its own (its slot, the swipes, the zoom,
    /// the source's card) and its environment: two runs of the grid give equal values unless this
    /// card's own state changed (`GridCardView`).
    private func cardModel(_ card: GridCard) -> GridCardModel {
        GridCardModel.make(tab: card.tab, index: card.index, departedRect: card.departed?.rect, layout: layout,
                           hiddenTabId: hiddenTabId, departingTabId: departingTabId, dragging: dragging,
                           held: holds(card.tab.id), selecting: selecting, selection: selection,
                           canReorder: source.supportsReordering)
    }

    /// An unbuilt card's accessibility element, named as its built card is. Its actions go
    /// through `live`, so they act on the grid as it is when they run.
    func standIn(_ m: GridCardModel) -> CardStandIn {
        let id = m.tab.id
        let label = m.pinned ? "\(m.tab.title), Pinned" : "\(m.tab.title), tab"
        let live = live
        // Select Tabs: the element toggles the card and says its state, as a built card's does.
        if m.selecting {
            return CardStandIn(label: label, rect: m.rect, open: { live.grid?.toggleSelected(id) }, close: nil,
                               selected: m.selected)
        }
        return CardStandIn(label: label, rect: m.rect,
                           open: { live.grid?.onSelect(id) },
                           close: m.pinned ? nil : { Task { _ = await live.grid?.closeTapped(id) } })
    }

    /// A card kept built outside the band: a gesture or the zoom owns it.
    private func holds(_ id: String) -> Bool {
        id == hiddenTabId || id == departingTabId || id == dragging || id == swipes.menuCard || swipes.isRaised(id)
    }

    /// One grid card with its tap, long press and swipe; pinned tabs are
    /// capsules in the pinned area. Equal from one run of the grid to the next unless its own
    /// state changed: a flag of the grid's (the zoom's start, its arrival) re-runs the grid's body
    /// and none of its cards.
    // perf-hot: O(1) per card per grid body; cards off the keep band are not built tabs-grid-residency
    @ViewBuilder private func gridCardView(_ card: GridCard) -> some View {
        let id = card.tab.id
        let model = cardModel(card)
        if model.pinned {
            GridCardView(model: model, slot: residency.slot(id), live: live)
                .equatable()
                .zIndex(Double(card.index))
                .transition(.opacity)
        } else {
            GridCardView(model: model, slot: residency.slot(id), live: live)
                .equatable()
                // Explicit stacking in grid order: cards crossing in a reflow
                // keep their order.
                .zIndex(swipes.isDeparting(id) ? 20_000 : swipes.isRaised(id) ? 10_000 : Double(card.index))
                .transition(.asymmetric(insertion: .opacity, removal: .opacity.combined(with: .scale(scale: 0.9))))
        }
    }

    /// The close button's inset on this grid's cards (`OverviewLayout.closeInset`).
    private var closeInset: CGFloat { layout.closeInset(radius: layout.cardRadius, close: theme.metrics.cardClose) }

    /// The close button's hit area in a card (its glyph and 4 pt around it), which the card's
    /// UIKit interaction passes to it.
    private func closeHitRect(card: CGSize) -> CGRect {
        let side = theme.metrics.cardClose + 2 * OverviewLayout.closeInset
        let inset = closeInset - OverviewLayout.closeInset
        return CGRect(x: card.width - inset - side, y: inset, width: side, height: side)
    }

    // MARK: A card's actions, run on the grid as it is when they run (`live`)

    func toggleSelected(_ id: String) { selection.toggle(id) }

    func cardOpened(_ id: String) {
        if selecting { selection.toggle(id) } else { onSelect(id) }
    }

    func cardTapped(_ id: String) {
        if selecting { selection.toggle(id) }
        else if gridInteractive { onSelect(id) } else if swipeInteractive { onQueueSelect(id) }
    }

    func pinnedTapped(_ id: String) {
        if selecting { selection.toggle(id) } else if gridInteractive { onSelect(id) }
    }

    func cardTouchedDown(_ id: String) {
        if !selecting { source.warmAhead(id) }
    }

    func cardMenu(_ tab: TabsKitTab) -> [[CardMenuEntry]] { selecting ? [] : menuSections(tab) }

    func setDragging(_ id: String?) { dragging = id }

    func cardPanned(_ tab: TabsKitTab, rect r: CGRect, _ phase: CardSwipePhase) {
        guard gridInteractive || tab.id != hiddenTabId, !selecting else { return }
        let rm = UIAccessibility.isReduceMotionEnabled
        guard CardGestures.swipeAllowed(card: tab.id, pressed: nil, reordering: dragging) else {
            if swipes.isRaised(tab.id), !swipes.isDeparting(tab.id) { swipes.cancel(tab.id, reduceMotion: rm) }
            return
        }
        let swipes = swipes, source = source, onClose = onClose, onSelect = onSelect
        switch phase {
        case .changed(let dx):
            swipes.track(tab.id, translation: dx, reduceMotion: rm, cardWidth: r.width,
                         onFling: { swipes.countHold = $0 ? max(1, source.tabs.count - 1) : nil })
        case .ended(_, let v):
            swipes.release(tab.id, velocity: v, card: r, reduceMotion: rm,
                           departing: { DepartingCard(id: tab.id, tab: tab, rect: r) },
                           onCommit: { swipes.countHold = max(1, source.tabs.count - 1) }) {
                let closed = await onClose(tab.id)
                // Safari opens the last tab when a swipe leaves only one.
                if closed, source.tabs.count == 1, let last = source.tabs.first { onSelect(last.id) }
                return closed
            }
        case .cancelled: swipes.cancel(tab.id, reduceMotion: rm)
        }
    }

    func cardMenuPreview(_ tab: TabsKitTab, card r: CGRect, scale: CGFloat) -> AnyView {
        AnyView(CardMenuPreview(scale: scale, card: r.size, radius: layout.cardRadius,
                                page: layout.wholePageCards ? layout.size : nil,
                                shownMinX: layout.shownMinX, shownWidth: layout.shownWidth) {
            source.card(for: tab)
                .offset(y: -source.cardContentOffset(for: tab.id, visibleHeight: layout.cardPageHeight))
        }
            .environment(\.tabsKitTheme, theme))
    }

    /// A built card: drawn from `m` (and what the card observes), its actions through `live`.
    @ViewBuilder func builtCard(_ m: GridCardModel) -> some View {
        if m.pinned { pinnedCardView(m) } else { tabCardView(m) }
    }

    @ViewBuilder private func tabCardView(_ m: GridCardModel) -> some View {
        let tab = m.tab, id = m.tab.id, r = m.rect
        let live = live, swipes = swipes
        TabCard(title: tab.title, systemImage: tab.systemImage, pageSize: layout.size,
                shownMinX: layout.shownMinX, shownWidth: layout.shownWidth, width: r.width, height: r.height,
                radius: layout.cardRadius, closeInset: closeInset, showsClose: !m.selecting,
                selected: m.selecting ? m.selected : nil, chrome: zoom,
                contentHidden: m.contentHidden,
                onOpen: { live.grid?.cardOpened(id) },
                onClose: { Task { _ = await live.grid?.closeTapped(id) } }) {
            source.card(for: tab)
                .offset(y: -source.cardContentOffset(for: id, visibleHeight: layout.cardPageHeight))
        }
        // Under its lifted long-press preview, and while it is dragged to
        // another slot (the dragged card is the card), the card is hidden.
        .opacity(swipes.menuCard == id || m.dragged ? 0 : 1)
        .overlay(alignment: .topLeading) {
            if m.selecting {
                if layout.adaptiveColumns {
                    IPadSelectionMark(selected: m.selected, size: r.size, radius: layout.cardRadius, inset: closeInset)
                } else {
                    // Where the close button is outside the mode, and concentric with it.
                    SelectionMark(selected: m.selected, width: r.width, height: r.height, radius: layout.cardRadius,
                                  inset: closeInset - (SelectionCheck.side - theme.metrics.cardClose) / 2)
                }
            }
        }
        // Tap, swipe, the system context menu (the card lifts into its
        // preview) and a drag from the lifted preview, in UIKit.
        .overlay(alignment: .topLeading) {
            CardInteraction(
                card: r.size, radius: layout.cardRadius,
                passThrough: m.selecting ? nil : closeHitRect(card: r.size),
                menu: { live.grid?.cardMenu(tab) ?? [] },
                preview: { scale in live.grid?.cardMenuPreview(tab, card: r, scale: scale) ?? AnyView(EmptyView()) },
                dragKey: m.selecting || !m.canReorder ? nil : id,
                onMenu: { open in swipes.menuChanged(id, open) },
                onTouchDown: { live.grid?.cardTouchedDown(id) },
                onTap: { live.grid?.cardTapped(id) },
                onPan: { phase in live.grid?.cardPanned(tab, rect: r, phase) },
                onDragStart: { live.grid?.setDragging(id) },
                onDragEnd: { live.grid?.setDragging(nil) },
                accessibility: UIDevice.current.userInterfaceIdiom == .pad ? .init(
                    label: "\(tab.title), tab",
                    selected: m.selecting ? m.selected : nil,
                    close: m.selecting ? nil : { Task { _ = await live.grid?.closeTapped(id) } }
                ) : nil)
            .frame(width: r.width, height: r.height + theme.metrics.titleRow)
        }
        .opacity(swipes.opacity(id))
        // Lifted about the card's centre while swiped (× 1.093).
        .scaleEffect(swipes.scale(id), anchor: UnitPoint(x: 0.5, y: r.height / 2 / max(1, r.height + 25)))
        .offset(x: r.minX + swipes.offset(id), y: r.minY)
    }

    @ViewBuilder private func pinnedCardView(_ m: GridCardModel) -> some View {
        let tab = m.tab, id = m.tab.id, r = m.rect
        let live = live, swipes = swipes, theme = theme
        PinnedCard(title: tab.title, systemImage: tab.systemImage, width: r.width, height: r.height,
                   selected: m.selecting ? m.selected : nil)
            .opacity(swipes.menuCard == id ? 0 : 1)
            .overlay {
                CardInteraction(
                    card: r.size, radius: r.height / 2, passThrough: nil,
                    menu: { live.grid?.cardMenu(tab) ?? [] },
                    preview: { scale in
                        AnyView(PinnedCard(title: tab.title, systemImage: tab.systemImage, width: r.width * scale, height: r.height * scale, selected: nil)
                            .environment(\.tabsKitTheme, theme))
                    },
                    dragKey: nil,
                    onMenu: { open in swipes.menuChanged(id, open) },
                    onTouchDown: { live.grid?.cardTouchedDown(id) },
                    onTap: { live.grid?.pinnedTapped(id) },
                    onPan: { _ in }, onDragStart: {}, onDragEnd: {})
            }
            .offset(x: r.minX, y: r.minY)
    }

    /// Safari's card menu: Copy Link, Pin Tab, Duplicate Tab (the source's
    /// items, Pin after the first), Select Tabs, Close Tab, then Close Other
    /// Tabs after a separator. A pinned tab: the source's first item, Unpin
    /// Tab, Select Tabs, Close Tab. (Safari's Move Tab moves a tab to another
    /// tab group; the kit has no tab groups.)
    private func menuSections(_ tab: TabsKitTab) -> [[CardMenuEntry]] {
        let pinned = source.pinnedTabIDs.contains(tab.id)
        var own = source.cardMenu(for: tab).flatMap { $0 }.map { item in
            CardMenuEntry(title: item.title, symbol: item.systemImage, destructive: item.isDestructive) { item.action() }
        }
        if pinned { own = Array(own.prefix(1)) }
        var main = own
        if source.supportsPinning {
            let pin = pinned
                ? CardMenuEntry(title: "Unpin Tab", symbol: "pin.slash") { source.setPinned([tab.id], false) }
                : CardMenuEntry(title: "Pin Tab", symbol: "pin") { source.setPinned([tab.id], true) }
            main.insert(pin, at: min(1, main.count))
        }
        main.append(CardMenuEntry(title: "Select Tabs", symbol: "checkmark.circle") { beginSelecting(tab.id) })
        main.append(CardMenuEntry(title: "Close Tab", symbol: "xmark", destructive: true) { Task { _ = await closeTapped(tab.id) } })
        var sections = [main]
        if !pinned, source.tabs.count > 1 {
            let others = source.tabs.map(\.id).filter { $0 != tab.id && !source.pinnedTabIDs.contains($0) }
            sections.append([CardMenuEntry(title: "Close Other Tabs", symbol: "xmark", destructive: true) {
                for o in others { Task { _ = await onClose(o) } }
            }])
        }
        return sections
    }

    private func beginSelecting(_ id: String) {
        selection = TabSelection()
        selection.toggle(id)
        selecting = true
        // In the same update as the row below, so a host's bar gives its row up as the mode's
        // controls take it (told a frame later, the bar's title showed under them for that frame).
        source.overviewSelectingChanged(true)
    }

    private func endSelecting() {
        selection = TabSelection()
        guard selecting else { return }
        selecting = false
        source.overviewSelectingChanged(false)
    }

    /// On iPad, Select Tabs replaces the host's navigation items in their own row.
    private var topControlCenter: CGFloat {
        let m = theme.metrics
        if m.hostBar, UIDevice.current.userInterfaceIdiom == .pad {
            return ToolbarLayout.topBarY(metrics: m, safeTop: layout.safeTop) + m.control / 2
        }
        return layout.safeTop + 4 + m.overviewTopControl / 2
    }

    /// Select Tabs' top row: Close (with a confirmation) and More (Pin, Copy Links) on the leading
    /// side, the count as the row's title ("3 Selected", as the system's lists title a bar while
    /// selecting; on iPad it is the bottom bar's label), and Done. One row with one layout
    /// (`SelectBarRow`): each part has its own span of the row's width, so a long word, a narrow
    /// screen or a large text size truncates the title and never draws one part over another.
    /// With a host bar this is the bar's row, and the host shows nothing of its own in it
    /// meanwhile (`TabsDataSource.overviewSelectingChanged`).
    private var selectControls: some View {
        let d = theme.metrics.overviewTopControl
        let y = topControlCenter
        // Inside a side inset, and past the part of the window controls' corner beyond it.
        let leadingX = layout.bandMinX + ToolbarLayout.topLeading(
            metrics: theme.metrics, rowY: y - d / 2, corner: ToolbarLayout.bandCorner(leadingCorner, safeLeading: layout.bandMinX))
        let trailingX = layout.bandMaxX - theme.metrics.topSideInset
        let ids = source.tabs.map(\.id)
        let keys = selection.keys(in: ids)
        let links = source.links(for: keys)
        let more = selection.more(pins: source.supportsPinning, links: links.count, anyLinks: !source.links(for: ids).isEmpty)
        return SelectBarRow(spacing: 8) {
            // Each menu its own view of plain values: this runs again with every change of the
            // grid's tabs (a title, a page's progress), and a menu built inline was built again
            // with it, open or not, dropping the finger's row.
            HStack(spacing: 0) {
                OverviewSelectCloseMenu(closeTitle: selection.closeTitle, keys: keys, side: d, actions: menuActions)
                    .equatable()
                if more.isOffered {
                    OverviewSelectMoreMenu(more: more, keys: keys, links: links, side: d, glyph: theme.metrics.toolbarGlyph, actions: menuActions)
                        .equatable()
                }
            }
            .foregroundStyle(theme.colors.label)
            .padding(.horizontal, 6)
            .cmuxTabsGlassEffect(.regular.interactive(), in: .capsule)

            // The row's title: a navigation title's size, as the workspace's it stands in for.
            // On iPad the count is the bottom bar's label instead (`bottomBar`).
            if UIDevice.current.userInterfaceIdiom != .pad {
                Text(selection.title)
                    .font(.headline)
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                    .foregroundStyle(theme.colors.label)
                    .lineLimit(1)
                    .frame(height: d)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("tabs.select.title")
            }

            Button { endSelecting() } label: {
                Image(systemName: "checkmark").font(.system(size: theme.metrics.doneGlyph, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: d, height: d).contentShape(.circle)
            }
            .buttonStyle(.plain)
            .cmuxTabsGlassEffect(.regular.tint(theme.colors.accent).interactive(), in: .circle)
            .accessibilityLabel("Done")
            .accessibilityIdentifier("tabs.select.done")
        }
        // Leading edge 20 pt in (past the iPad window controls' corner, as the page's Back), to
        // 20 pt from the trailing edge, inside the side insets.
        .frame(width: max(0, trailingX - leadingX), height: d)
        .position(x: (leadingX + trailingX) / 2, y: y)
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    private var topControls: some View {
        let d = theme.metrics.overviewTopControl
        let y = topControlCenter
        return ZStack(alignment: .topLeading) {
            OverviewMoreMenu(source: source, side: d, glyph: theme.metrics.toolbarGlyph, actions: menuActions)
                .equatable()
                .cmuxTabsGlassEffect(.regular.interactive(), in: .circle)
                .position(x: layout.bandMaxX - 20 - d / 2, y: y)
                .accessibilityLabel("More")
                .accessibilityIdentifier("tabs.overview.more")
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    /// The grid's reflow: the theme's, or after a ✕ the same curve cued to
    /// time the count (`CardSwipeState.holdCountForTapClose`).
    private var reflowAnimation: Animation {
        let reflow = theme.motion.resolve(theme.motion.reflow)
        guard swipes.reflowCue != 0, reflow == Animation(SafariCurveAnimation(curve: .reflow)) else { return reflow }
        return .safari(.reflow, cue: swipes.reflowCue)
    }

    /// A card's ✕ (or the menu's Close Tab): the count waits for the reflow.
    func closeTapped(_ id: TabsKitTab.ID) async -> Bool {
        #if DEBUG
        GridReflowLog.shared.begin(kind: "close")
        #endif
        if !UIAccessibility.isReduceMotionEnabled { swipes.holdCountForTapClose(max(1, source.tabs.count)) }
        return await onClose(id)
    }

    private func bottomBar(count: Int) -> some View {
        let bar = layout.barRect
        // One glass container for the bar: the controls share one backdrop
        // capture, re-rendered on every scroll frame (spacing 0: they never
        // blend into one shape).
        return cmuxTabsGlassContainer(spacing: 0) {
        ZStack(alignment: .topLeading) {
            // Glass ignores inherited opacity: out of the hierarchy while selecting.
            if !selecting {
            // Several kinds: (+) asks which.
            newTabButton
                .cmuxTabsGlassEffect(.regular.interactive(), in: .circle)
                .position(x: layout.bandMinX + 38 + 24, y: bar.midY)
                .accessibilityIdentifier("tabs.overview.new")
            }

            // One glass shape per control (nested glass reads as a double background).
            // On iPad keep the first row of cards clear and show one count at a time.
            Group {
                if selecting, UIDevice.current.userInterfaceIdiom == .pad {
                    Text(selection.title)
                } else {
                    TabCountLabel(swipes: swipes, count: count)
                }
            }
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.colors.label)
                .padding(.horizontal, 22)
                .frame(height: theme.metrics.overviewTopControl)
                .cmuxTabsGlassEffect(.regular, in: .capsule)
                .position(x: layout.bandMidX, y: bar.midY)
                // Safari swaps the count at once (no crossfade).
                .contentTransition(.identity)
                .transaction { $0.animation = nil }
                .accessibilityIdentifier("tabs.overview.count")

            if !selecting {
            Button(action: onDone) {
                Image(systemName: "checkmark").font(.system(size: theme.metrics.doneGlyph, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: theme.metrics.overviewTopControl, height: theme.metrics.overviewTopControl).contentShape(.circle)
            }
            .buttonStyle(.plain)
            .cmuxTabsGlassEffect(.regular.tint(theme.colors.accent).interactive(), in: .circle)
            .position(x: layout.bandMaxX - 38 - 24, y: bar.midY)
            .accessibilityLabel("Done")
            .accessibilityIdentifier("tabs.overview.done")
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        }
    }

    /// (+): one kind makes it at once; several make it a menu ("New", with a hint naming them).
    private var newTabButton: some View {
        OverviewNewTabMenu(options: source.newTabOptions, side: theme.metrics.overviewTopControl, actions: menuActions)
            .equatable()
    }

    /// The grid's menus' rows run through `menuActions`, set here to this run's grid.
    private func bindMenuActions() {
        let source = source
        let onClose = onClose
        let onNewTab = onNewTab
        let onCloseAll = onCloseAll
        let selecting = $selecting
        let selection = $selection
        // `endSelecting()`, on the bindings this closure keeps.
        let endSelecting = {
            selection.wrappedValue = TabSelection()
            guard selecting.wrappedValue else { return }
            selecting.wrappedValue = false
            source.overviewSelectingChanged(false)
        }
        menuActions.run = { action in
            switch action {
            case let .newTab(option): onNewTab(option)
            case .newTabUnavailable: source.newTabUnavailable()
            case let .close(keys):
                endSelecting()
                for k in keys { Task { _ = await onClose(k) } }
            case let .pin(keys):
                source.setPinned(keys, true)
                endSelecting()
            case let .copy(links):
                UIPasteboard.general.string = links.map(\.absoluteString).joined(separator: "\n")
                endSelecting()
            case .closeAll: onCloseAll()
            }
        }
    }
}

/// Safari's context-menu preview of a card: its content at `scale` (1: the
/// card lifts and UIKit grows it to Safari's 195.7 x 275), corner scaled too.
struct CardMenuPreview<Content: View>: View {
    var scale: CGFloat
    var card: CGSize
    var radius: CGFloat
    /// A card of the page's band (`OverviewLayout.wholePageCards`): the content is laid out at the
    /// page's size and cropped to the band, as the grid's card is, so the lifted card shows what the
    /// card showed. nil: laid out at the card's own size (Safari's iPhone card).
    var page: CGSize? = nil
    var shownMinX: CGFloat = 0
    var shownWidth: CGFloat? = nil
    @ViewBuilder var content: Content

    var body: some View {
        ScaledContent(pageSize: page ?? CGSize(width: card.width * scale, height: card.height * scale),
                      shownMinX: page == nil ? 0 : shownMinX, shownWidth: page == nil ? nil : shownWidth) { content }
            .frame(width: card.width * scale, height: card.height * scale, alignment: .top)
            .clipShape(.rect(cornerRadius: radius * scale, style: .continuous))
    }
}

/// Safari's pinned tab: a 30 pt capsule (177 x 30, black, icon, semibold
/// title, a pin in a 22 pt circle on the right).
struct PinnedCard: View {
    var title: String
    var systemImage: String
    var width: CGFloat
    var height: CGFloat
    var selected: Bool?
    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            Image(tabsSymbol: systemImage).font(.system(size: 15)).foregroundStyle(.white.opacity(0.6))
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
            Spacer(minLength: 4)
            // Select Tabs: the cards' mark in the pin's place.
            if let selected {
                SelectionCheck(selected: selected, size: 22)
            } else {
                ZStack {
                    Circle().fill(Color.white.opacity(0.12)).frame(width: 22, height: 22)
                    Image(systemName: "pin.fill").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .padding(.leading, 9).padding(.trailing, 4)
        .frame(width: width, height: height)
        .background(Color.black, in: .capsule)
        .overlay {
            if selected == true {
                Capsule().strokeBorder(theme.colors.selectionFill ?? theme.colors.accent, lineWidth: SelectionMark.outline)
                    .padding(-SelectionMark.gap)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), Pinned")
        .accessibilityValue(selected.map { $0 ? "Selected" : "Not Selected" } ?? "")
        .accessibilityAddTraits(selected == true ? [.isButton, .isSelected] : .isButton)
    }
}

/// iPad Safari draws a 3 pt ring just outside the preview. The badge replaces
/// the close button in place, independent of the ring and the card's title.
private struct IPadSelectionMark: View {
    let selected: Bool
    let size: CGSize
    let radius: CGFloat
    let inset: CGFloat
    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast

    // Safari's outline includes the preview shadow. Match the middle of
    // the visible stroke in each appearance. The badge stays system blue.
    private static let outline = TabsKitTheme.Colors.pair(0x0080F0, 0x428AF0)

    var body: some View {
        let diameter = theme.metrics.cardClose
        let line: CGFloat = 3
        let blue = Color(uiColor: .systemBlue)
        Group {
            if selected {
                Circle().fill(blue)
                    .overlay {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                    }
            } else {
                Circle().strokeBorder(Color(uiColor: .systemFill), lineWidth: 2)
            }
        }
        .frame(width: diameter, height: diameter)
        .padding([.top, .trailing], inset)
        .frame(width: size.width, height: size.height, alignment: .topTrailing)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: radius + line, style: .continuous)
                    .strokeBorder(contrast == .increased ? blue : Self.outline, lineWidth: line)
                    .padding(-line)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Reorders the grid while a card is dragged from its lifted preview.
struct CardReorderDrop: DropDelegate {
    let layout: OverviewLayout
    let ids: [String]
    let pinned: Int
    let canMove: Bool
    @Binding var dragging: String?
    let move: (String, Int) -> Void

    func validateDrop(info: DropInfo) -> Bool { canMove && dragging != nil }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if canMove, let key = dragging, let slot = layout.slot(at: info.location), slot >= pinned, slot < ids.count, ids[slot] != key {
            move(key, slot)
        }
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}
/// The bar's "N Tabs", apart from the grid's body: it follows a close's own
/// clock (`CardSwipeState.countHold`) without re-rendering the cards.
struct TabCountLabel: View {
    var swipes: CardSwipeState
    var count: Int

    var body: some View {
        let shown = swipes.countHold ?? count
        Text(shown == 1 ? "1 Tab" : "\(shown) Tabs")
    }
}
#endif
