#if os(iOS)
import SwiftUI
import UIKit

/// What a grid card is drawn with and acts on: the grid's values and references as of its last
/// run, set on each run (`TabOverview.cardContext`) into `GridCardLive`, which the cards hold.
///
/// It holds no copy of `TabOverview`: the grid's `@State` holds `GridCardLive`, so a copy of the
/// grid in it was a cycle (box, grid, its state, box) that kept a closed page's screen, its source
/// and its state alive whether the page closed on its page, on the grid or mid-zoom
/// (ClosedPageFreedTests). Writes go through bindings to the grid's state, so an action acts on
/// the grid as it is when it runs.
@MainActor
struct GridCardContext<Source: TabsDataSource> {
    let source: Source
    let swipes: CardSwipeState
    /// The cards' title and close button fade, read only by those views (`CardChromeSource`).
    let chrome: any CardChromeSource
    let layout: OverviewLayout
    let theme: TabsKitTheme
    let selecting: Bool
    /// Cards take taps (the grid is settled).
    let gridInteractive: Bool
    /// Cards take swipes (settled, or a zoom heading to the grid).
    let swipeInteractive: Bool
    /// Card hidden while the zooming page stands in for it.
    let hiddenTabId: String?
    let selection: Binding<TabSelection>
    let dragging: Binding<String?>
    /// Select Tabs mode (the screen's).
    let selectingMode: Binding<Bool>
    let onSelect: (String) -> Void
    let onClose: (String) async -> Bool
    let onQueueSelect: (String) -> Void
}

@MainActor
extension GridCardContext {
    /// An unbuilt card's accessibility element, named as its built card is. Its actions go
    /// through `live` (the newest context), so they act on the grid as it is when they run.
    func standIn(_ m: GridCardModel, live: GridCardLive<Source>) -> CardStandIn {
        let id = m.tab.id
        let label = m.pinned ? "\(m.tab.title), Pinned" : "\(m.tab.title), tab"
        // Select Tabs: the element toggles the card and says its state, as a built card's does.
        if m.selecting {
            return CardStandIn(label: label, rect: m.rect, open: { live.context?.toggleSelected(id) }, close: nil,
                               selected: m.selected)
        }
        return CardStandIn(label: label, rect: m.rect,
                           open: { live.context?.onSelect(id) },
                           close: m.pinned ? nil : { Task { _ = await live.context?.closeTapped(id) } })
    }

    /// The close button's inset on this grid's cards (`OverviewLayout.closeInset`).
    var closeInset: CGFloat { layout.closeInset(radius: layout.cardRadius, close: theme.metrics.cardClose) }

    /// The close button's hit area in a card (its glyph and 4 pt around it), which the card's
    /// UIKit interaction passes to it.
    func closeHitRect(card: CGSize) -> CGRect {
        let side = theme.metrics.cardClose + 2 * OverviewLayout.closeInset
        let inset = closeInset - OverviewLayout.closeInset
        return CGRect(x: card.width - inset - side, y: inset, width: side, height: side)
    }

    // MARK: A card's actions, run with the grid's values as of its last run (`live`)

    func toggleSelected(_ id: String) { selection.wrappedValue.toggle(id) }

    func cardOpened(_ id: String) {
        if selecting { selection.wrappedValue.toggle(id) } else { onSelect(id) }
    }

    func cardTapped(_ id: String) {
        if selecting { selection.wrappedValue.toggle(id) }
        else if gridInteractive { onSelect(id) } else if swipeInteractive { onQueueSelect(id) }
    }

    func pinnedTapped(_ id: String) {
        if selecting { selection.wrappedValue.toggle(id) } else if gridInteractive { onSelect(id) }
    }

    func cardTouchedDown(_ id: String) {
        if !selecting { source.warmAhead(id) }
    }

    func cardMenu(_ tab: TabsKitTab) -> [[CardMenuEntry]] { selecting ? [] : menuSections(tab) }

    func setDragging(_ id: String?) { dragging.wrappedValue = id }

    func cardPanned(_ tab: TabsKitTab, rect r: CGRect, _ phase: CardSwipePhase) {
        guard gridInteractive || tab.id != hiddenTabId, !selecting else { return }
        let rm = UIAccessibility.isReduceMotionEnabled
        guard CardGestures.swipeAllowed(card: tab.id, pressed: nil, reordering: dragging.wrappedValue) else {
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
    @ViewBuilder func builtCard(_ m: GridCardModel, live: GridCardLive<Source>) -> some View {
        if m.pinned { pinnedCardView(m, live: live) } else { tabCardView(m, live: live) }
    }

    @ViewBuilder func tabCardView(_ m: GridCardModel, live: GridCardLive<Source>) -> some View {
        let tab = m.tab, id = m.tab.id, r = m.rect
        let swipes = swipes
        TabCard(title: tab.title, systemImage: tab.systemImage, pageSize: layout.size,
                shownMinX: layout.shownMinX, shownWidth: layout.shownWidth, width: r.width, height: r.height,
                radius: layout.cardRadius, closeInset: closeInset, showsClose: !m.selecting,
                selected: m.selecting ? m.selected : nil, chrome: chrome,
                contentHidden: m.contentHidden,
                onOpen: { live.context?.cardOpened(id) },
                onClose: { Task { _ = await live.context?.closeTapped(id) } }) {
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
                menu: { live.context?.cardMenu(tab) ?? [] },
                preview: { scale in live.context?.cardMenuPreview(tab, card: r, scale: scale) ?? AnyView(EmptyView()) },
                dragKey: m.selecting || !m.canReorder ? nil : id,
                onMenu: { open in swipes.menuChanged(id, open) },
                onTouchDown: { live.context?.cardTouchedDown(id) },
                onTap: { live.context?.cardTapped(id) },
                onPan: { phase in live.context?.cardPanned(tab, rect: r, phase) },
                onDragStart: { live.context?.setDragging(id) },
                onDragEnd: { live.context?.setDragging(nil) },
                accessibility: UIDevice.current.userInterfaceIdiom == .pad ? .init(
                    label: "\(tab.title), tab",
                    selected: m.selecting ? m.selected : nil,
                    close: m.selecting ? nil : { Task { _ = await live.context?.closeTapped(id) } }
                ) : nil)
            .frame(width: r.width, height: r.height + theme.metrics.titleRow)
        }
        .opacity(swipes.opacity(id))
        // Lifted about the card's centre while swiped (× 1.093).
        .scaleEffect(swipes.scale(id), anchor: UnitPoint(x: 0.5, y: r.height / 2 / max(1, r.height + 25)))
        .offset(x: r.minX + swipes.offset(id), y: r.minY)
    }

    @ViewBuilder func pinnedCardView(_ m: GridCardModel, live: GridCardLive<Source>) -> some View {
        let tab = m.tab, id = m.tab.id, r = m.rect
        let swipes = swipes, theme = theme
        PinnedCard(title: tab.title, systemImage: tab.systemImage, width: r.width, height: r.height,
                   selected: m.selecting ? m.selected : nil)
            .opacity(swipes.menuCard == id ? 0 : 1)
            .overlay {
                CardInteraction(
                    card: r.size, radius: r.height / 2, passThrough: nil,
                    menu: { live.context?.cardMenu(tab) ?? [] },
                    preview: { scale in
                        AnyView(PinnedCard(title: tab.title, systemImage: tab.systemImage, width: r.width * scale, height: r.height * scale, selected: nil)
                            .environment(\.tabsKitTheme, theme))
                    },
                    dragKey: nil,
                    onMenu: { open in swipes.menuChanged(id, open) },
                    onTouchDown: { live.context?.cardTouchedDown(id) },
                    onTap: { live.context?.pinnedTapped(id) },
                    onPan: { _ in }, onDragStart: {}, onDragEnd: {})
            }
            .offset(x: r.minX, y: r.minY)
    }

    /// Safari's card menu: Copy Link, Pin Tab, Duplicate Tab (the source's
    /// items, Pin after the first), Select Tabs, Close Tab, then Close Other
    /// Tabs after a separator. A pinned tab: the source's first item, Unpin
    /// Tab, Select Tabs, Close Tab. (Safari's Move Tab moves a tab to another
    /// tab group; the kit has no tab groups.)
    func menuSections(_ tab: TabsKitTab) -> [[CardMenuEntry]] {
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

    /// A card's ✕ (or the menu's Close Tab): the count waits for the reflow.
    func closeTapped(_ id: TabsKitTab.ID) async -> Bool {
        #if DEBUG
        GridReflowLog.shared.begin(kind: "close")
        #endif
        if !UIAccessibility.isReduceMotionEnabled { swipes.holdCountForTapClose(max(1, source.tabs.count)) }
        return await onClose(id)
    }

    func beginSelecting(_ id: String) {
        var picked = TabSelection()
        picked.toggle(id)
        selection.wrappedValue = picked
        selectingMode.wrappedValue = true
        // In the same update as the row below, so a host's bar gives its row up as the mode's
        // controls take it (told a frame later, the bar's title showed under them for that frame).
        source.overviewSelectingChanged(true)
    }
}
#endif
