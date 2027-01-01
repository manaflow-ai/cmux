import CoreGraphics

/// Tab overview grid geometry (Mobile Safari, device-measured on an
/// iPhone 17 Pro Max): two columns with 16 pt insets and gutter, card
/// aspect 1.408, 23 pt title row, 16 pt between rows, first row 60 pt below
/// the safe area, 48 pt bottom bar 38 pt above the screen bottom.
///
/// Content coordinates are the grid's scroll content; screen coordinates
/// are content minus the scroll offset (the grid fills the screen).
struct OverviewLayout: Equatable, Sendable {
    var size: CGSize
    var safeTop: CGFloat
    var safeBottom: CGFloat
    var count: Int
    /// The first `pinned` items are pinned: Safari shows them as capsules
    /// (177 x 30, two per row, 16 pt apart) above the grid.
    var pinned: Int = 0
    /// The screen's leading and trailing safe-area insets (iPhone Duo's vertical bar on one
    /// side; 0 on other iPhones). Cards and the grid's controls lay out between them; the
    /// backdrop and the bottom bar's band still span the screen. Each side is its own: never
    /// mirrored.
    var safeLeading: CGFloat = 0
    var safeTrailing: CGFloat = 0
    /// A regular width and height (iPhone Duo's inner display, an iPad): a card is the page's band
    /// (between its side insets, where the page's content is) and shows all of it, as Safari's tab
    /// overview on iPad shows whole pages, so a page zooms into its card with no band of empty card
    /// under it and nothing from under the Workspaces list or the side strip in it. Otherwise
    /// Safari's iPhone card, which shows the top of a taller page across its whole width.
    var wholePageCards = false
    /// The page's leading points under an opaque column beside it (`TabsKitMetrics.leadingInsetCovered`:
    /// the Workspaces list): never seen on the page. A zoom runs between what is seen of the page
    /// (`seenMinX` on) and the card, so it never brings the empty page from under the list into
    /// view at the list's edge. 0: the page is seen whole.
    var coveredLeading: CGFloat = 0
    /// The bottom of a host's navigation bar over the grid (`TabsKitTheme.Metrics.hostBar`), in
    /// screen points; 0 without one. The grid keeps a top row of `topRow` points below `safeTop`
    /// for its controls; a host bar sits in that row. Where the bar runs past it (iPhone Duo's
    /// inner display in landscape: the window's top inset is 0, its status bar in the side strip,
    /// and the bar with the workspace's title and subtitle ends at 82 pt), everything below the
    /// row moves down by the overflow (`barOverflow`). On iPhone the bar ends within the row
    /// (54 pt below the window's top in portrait), so nothing moves.
    var barBottom: CGFloat = 0
    /// On iPad the available detail width changes with the sidebar and the window.
    var adaptiveColumns = false
    /// What of its page a card shows (`TabsKitCardShape`).
    var shape: TabsKitCardShape = .safari
    /// The page's points above and below its content (`TabsKitCardShape.viewport`): the top bar's
    /// inset, and the bottom bar's with what rests on it (`TabsDataSource.cardBottomChrome`).
    var chromeTop: CGFloat = 0
    var chromeBottom: CGFloat = 0
    /// The top row below `safeTop`: the grid's own top controls, or a host's bar.
    static let topRow: CGFloat = 54
    /// How far a host's bar runs past the top row (0 when it fits).
    var barOverflow: CGFloat { max(0, barBottom - (safeTop + Self.topRow)) }

    static let pinnedHeight: CGFloat = 30

    static let gridInset: CGFloat = 16
    static let titleRow: CGFloat = 23
    static let rowGap: CGFloat = 16
    /// Safari's iPhone card: height over width.
    static let safariCardAspect: CGFloat = 249.3 / 177.0
    /// The card's height over its width: the page band's with `wholePageCards`, else Safari's.
    var cardAspect: CGFloat {
        guard shownWidth > 0, size.height > 0 else { return Self.safariCardAspect }
        switch shape {
        case .safari: return wholePageCards ? size.height / shownWidth : Self.safariCardAspect
        case .viewport: return shownHeight / shownWidth
        case .page, .pageThree: return size.height / shownWidth
        }
    }
    /// The page's points a card leaves out above what it shows: the top bar's band with
    /// `viewport`, else none. The zoom brings the page there with its scale (`cardAnchorFraction`).
    var shownMinY: CGFloat { shape == .viewport ? min(max(0, chromeTop), size.height / 3) : 0 }
    /// The page's points between its bars (`viewport`): never under a third of the page, so a
    /// page whose bars are measured wrong still has a card.
    private var shownHeight: CGFloat {
        max(size.height / 3, size.height - shownMinY - min(max(0, chromeBottom), size.height / 3))
    }
    /// A card shows a part of its page laid out at the page's size (every shape but Safari's
    /// iPhone card, which lays its content out at the card's own size where it is lifted).
    var pageSizedCards: Bool { wholePageCards || shape != .safari }
    /// The page's points a card shows across: the band with `wholePageCards` (the page's leading
    /// inset, under the floating Workspaces list or a side strip, is left out), else the whole width.
    var shownMinX: CGFloat { wholePageCards ? bandMinX : 0 }
    var shownWidth: CGFloat { wholePageCards ? bandWidth : size.width }
    /// The page's height a card shows over the page's whole width (`tabsKitCardAspect`, which a
    /// card's content reads at the page's own size).
    var cardPageAspect: CGFloat {
        guard pageSizedCards, size.width > 0 else { return Self.safariCardAspect }
        return cardPageBottom / size.width
    }
    /// What is seen of the page: past `coveredLeading`, to its trailing edge (the zoom's page end).
    var seenMinX: CGFloat { coveredLeading }
    var seenWidth: CGFloat { size.width - coveredLeading }
    var seenRect: CGRect { CGRect(x: seenMinX, y: 0, width: seenWidth, height: size.height) }
    /// The page's span drawn into a zooming rect `width` wide: what is seen of the page (the whole
    /// page unless `coveredLeading`) full screen, the card's `shownMinX`/`shownWidth` on the card,
    /// linear in between with the card's content anchor, so the band lands on the card and nothing
    /// jumps on the way.
    func pageSpan(forWidth width: CGFloat) -> (minX: CGFloat, width: CGFloat) {
        Self.pageSpan(seenMinX: seenMinX, shownMinX: shownMinX, shownWidth: shownWidth, pageWidth: size.width,
                      cardward: cardAnchorFraction(width))
    }
    /// The page's span `cardward` of the way from what is seen of the page (0: from `seenMinX` to its
    /// trailing edge) to the card's band (1), each edge straight: the zoom's (`pageSpan(forWidth:)`)
    /// and the dock's landing (`QuickSlideGeometry`).
    static func pageSpan(seenMinX: CGFloat = 0, shownMinX: CGFloat, shownWidth: CGFloat, pageWidth: CGFloat,
                         cardward f: CGFloat) -> (minX: CGFloat, width: CGFloat) {
        let seenWidth = pageWidth - seenMinX
        return (seenMinX + f * (shownMinX - seenMinX), seenWidth + f * (shownWidth - seenWidth))
    }
    /// The close button's distance from the card's top and trailing edges. Safari's iPhone card:
    /// 4 pt. A card whose corner is much rounder (`wholePageCards`, a card two or three times an
    /// iPhone's) keeps the button concentric with that corner, as the button nests in an iPhone
    /// card's corner: a 4 pt inset put it out over the curve.
    func closeInset(radius: CGFloat, close: CGFloat) -> CGFloat {
        guard wholePageCards else { return Self.closeInset }
        return max(Self.closeInset, radius - close / 2)
    }
    static let closeInset: CGFloat = 4
    /// 15.2 pt at 196 pt wide on an iPhone 17 Pro Max device screenshot
    /// (continuous corner fitted to the edge profile); scaled with the card.
    static let baseCardRadius: CGFloat = 13.7
    static let control: CGFloat = 48

    /// A lone tab: Safari shows one larger card, centred (device: 294.7 pt
    /// wide at x 72.7 on a 440 pt iPhone 17 Pro Max, top 124; simulator:
    /// 268 pt at x 66.7 on 402, top 122), with the same aspect, close button
    /// insets and title row, and "1 Tab" in the bar.
    var isLone: Bool { count - pinned == 1 }

    /// The band between the side insets: the whole width where there are none.
    var bandMinX: CGFloat { safeLeading }
    var bandMaxX: CGFloat { max(safeLeading, size.width - safeTrailing) }
    var bandWidth: CGFloat { bandMaxX - bandMinX }
    var bandMidX: CGFloat { (bandMinX + bandMaxX) / 2 }

    /// Keep cards at least 224 pt wide before adding a third or later column. The phone
    /// and Duo keep two columns and their original edge rounding at every size.
    var columns: Int {
        adaptiveColumns ? max(2, Int((bandWidth - Self.gridInset) / (224 + Self.gridInset))) : shape.compactColumns
    }
    var columnWidth: CGFloat {
        ((bandWidth - CGFloat(columns + 1) * Self.gridInset) / CGFloat(columns)).rounded(.down)
    }

    private func columnX(_ column: Int) -> CGFloat {
        // Keep both outside margins exact and share any rounding among the gutters.
        let travel = bandWidth - 2 * Self.gridInset - columnWidth
        if column == columns - 1 { return bandMaxX - Self.gridInset - columnWidth }
        return bandMinX + Self.gridInset + (travel * CGFloat(column) / CGFloat(columns - 1)).rounded()
    }
    /// The card width: two thirds of the screen for a lone tab, else the
    /// column width.
    var cardWidth: CGFloat { isLone ? (bandWidth * 2 / 3).rounded() : columnWidth }
    var cardHeight: CGFloat { cardWidth * cardAspect }
    /// Page points a card shows, from `shownMinY` down.
    var cardPageHeight: CGFloat { shownWidth * cardAspect }
    /// Where a card ends, in page points from the page's top: what a card's content takes as the
    /// height it shows (`TabsDataSource.cardContentOffset(for:visibleHeight:)`, `tabsKitCardAspect`).
    var cardPageBottom: CGFloat { shownMinY + cardPageHeight }

    /// How far a rect `width` wide is from full screen (0: what is seen of the page, `seenWidth`)
    /// to a grid card (1): a card's content anchor moves with the zoom, so it never jumps.
    func cardAnchorFraction(_ width: CGFloat) -> CGFloat {
        guard seenWidth > cardWidth, cardWidth > 0 else { return 0 }
        return min(1, max(0, (seenWidth - width) / (seenWidth - cardWidth)))
    }
    /// On iPad Safari keeps the same corner on a lone tab and in every column.
    /// Its 22 pt close and selection circles sit 4 pt in, concentric with the corner.
    var cardRadius: CGFloat { adaptiveColumns ? 15 : Self.baseCardRadius * cardWidth / 177 }
    var pitch: CGFloat { cardHeight + Self.titleRow + Self.rowGap }
    /// Card top of the first row (122 on a 62 pt safe area).
    var top: CGFloat { pinnedTop + CGFloat(pinnedRows) * (Self.pinnedHeight + Self.rowGap) }
    /// The pinned area's first row (where the grid starts without pins).
    var pinnedTop: CGFloat { safeTop + 60 + barOverflow }
    var pinnedRows: Int { (pinned + columns - 1) / columns }
    var barRect: CGRect {
        let bottom = size.height - max(safeBottom, 20) - 4
        return CGRect(x: 0, y: bottom - Self.control, width: size.width, height: Self.control)
    }
    var bottomPadding: CGFloat { size.height - barRect.minY + 12 }
    var rows: Int { (count - pinned + columns - 1) / columns }
    var contentHeight: CGFloat { top + CGFloat(rows) * pitch - Self.rowGap + bottomPadding }
    var maxOffset: CGFloat { max(0, contentHeight - size.height) }

    /// Card frame in content coordinates.
    func card(_ index: Int) -> CGRect {
        if index < pinned {
            let x = columnX(index % columns), row = index / columns
            return CGRect(x: x, y: pinnedTop + CGFloat(row) * (Self.pinnedHeight + Self.rowGap), width: columnWidth, height: Self.pinnedHeight)
        }
        let index = index - pinned
        if isLone, index == 0 {
            return CGRect(x: bandMinX + (bandWidth - cardWidth) / 2, y: top, width: cardWidth, height: cardHeight)
        }
        let x = columnX(index % columns), row = index / columns
        return CGRect(x: x, y: top + CGFloat(row) * pitch, width: cardWidth, height: cardHeight)
    }

    /// Card frame on screen at scroll `offset` (may lie partly or wholly off screen).
    func screenFrame(_ index: Int, offset: CGFloat) -> CGRect {
        card(index).offsetBy(dx: 0, dy: -offset)
    }

    /// The tab zoom's card end: the card's content frame converted to the
    /// screen through the grid content's origin in screen coordinates
    /// (x 0, y = -scroll offset when the grid fills the screen).
    /// The card slot under `point` (grid content coordinates), counting
    /// the gaps around a card as that card; nil outside every slot.
    func slot(at point: CGPoint) -> Int? {
        (0..<count).first { card($0).insetBy(dx: -8, dy: -16).contains(point) }
    }

    /// This layout holding at least `index + 1` cards. The zoom's card end
    /// and the live page's card take the grid's own layout through this, so
    /// they land on the slot the grid draws (one tab plus the new tab's
    /// placeholder is two cards, not the lone centred card).
    func holding(_ index: Int) -> OverviewLayout {
        var grid = self
        grid.count = max(count, index + 1)
        return grid
    }

    func zoomEndpoint(_ index: Int, contentOrigin: CGPoint?, fallbackOffset: CGFloat) -> CGRect {
        let origin = contentOrigin ?? CGPoint(x: 0, y: -fallbackOffset)
        return card(index).offsetBy(dx: origin.x, dy: origin.y)
    }

    /// `rect` (screen, at the grid's resting scale) where the grid draws it
    /// now: scaled about the screen's center as the grid's settle animation
    /// scales it (`TabTransitionVariant.gridScale`, the same function the
    /// grid's `scaleEffect` uses). The zoom aims at this, computed in the same
    /// frame, so the page lands on its cell as the neighbours do, with no
    /// frame-late origin read through the scale.
    func zoomScaled(_ rect: CGRect, shown: Double, variant: TabTransitionVariant = .safari) -> CGRect {
        let k = CGFloat(variant.gridScale(shown: shown))
        guard k != 1 else { return rect }
        let cx = size.width / 2, cy = size.height / 2
        return CGRect(x: cx + (rect.minX - cx) * k, y: cy + (rect.minY - cy) * k,
                      width: rect.width * k, height: rect.height * k)
    }

    // MARK: The bars' edges

    /// The top band the grid scrolls under: the status bar and the top row (Back, the title,
    /// More), down to where the first row starts. The grid's scroll view takes it as a bar
    /// (`safeAreaBar`), so the system's scroll edge effect softens the cards under it, as
    /// Safari's overview does; nothing is drawn there and nothing is cut at its edge.
    var topEdgeBand: CGFloat { pinnedTop }
    /// The bottom band: the bar ((+), the count, Done) from 12 pt above it to the screen's
    /// bottom, where the last row stops.
    var bottomEdgeBand: CGFloat { bottomPadding }

    /// Points over which the live page (the active card on the grid, drawn above the grid)
    /// fades into a band, as the scroll edge softens the cards drawn in the grid.
    static let edgeFade: CGFloat = 20

    /// How much of the live page shows at screen `y` with the grid `shown` (0 page, 1 grid):
    /// all of it on the page; on the grid it fades out over `edgeFade` points into the top band
    /// (gone under the top row) and into the bottom bar (gone under its controls), so a card
    /// scrolled under a bar goes soft like its neighbours instead of being cut at a line.
    func pageAlpha(atY y: CGFloat, shown: Double) -> CGFloat {
        let s = CGFloat(min(1, max(0, shown)))
        let topEnd = topEdgeBand, topStart = topEnd - Self.edgeFade
        let bottomStart = size.height - bottomEdgeBand, bottomEnd = bottomStart + Self.edgeFade
        let top = y >= topEnd ? 1 : y <= topStart ? 0 : (y - topStart) / Self.edgeFade
        let bottom = y <= bottomStart ? 1 : y >= bottomEnd ? 0 : (bottomEnd - y) / Self.edgeFade
        return 1 - s * (1 - min(top, bottom))
    }

    /// `pageAlpha` as gradient stops down the screen (locations 0...1), for a mask.
    func pageFadeStops(shown: Double) -> [(location: CGFloat, alpha: CGFloat)] {
        guard size.height > 0 else { return [(0, 1), (1, 1)] }
        let topEnd = topEdgeBand, bottomStart = size.height - bottomEdgeBand
        let ys = [0, topEnd - Self.edgeFade, topEnd, bottomStart, bottomStart + Self.edgeFade, size.height]
            .map { min(size.height, max(0, $0)) }
        return ys.map { (location: $0 / size.height, alpha: pageAlpha(atY: $0, shown: shown)) }
    }

    /// Whether the card and its title row are fully on screen between the
    /// top controls and the bottom bar.
    func isFullyVisible(_ index: Int, offset: CGFloat) -> Bool {
        let r = screenFrame(index, offset: offset)
        // Below the top controls: 4 pt under the safe area, one bar control tall (and a host's
        // bar where it runs past the top row).
        return r.minY >= safeTop + 4 + Self.control + barOverflow && r.maxY + Self.titleRow <= barRect.minY
    }

    /// Scroll offset before zooming a page into card `index` (page -> grid,
    /// pinch-in), measured on safari-scroll-into-view-device.mp4: a card
    /// already fully visible keeps the current offset; otherwise the grid
    /// scrolls so the card sits where the first row does (its top at
    /// `top`), clamped to the content. Both recorded cases (index 5 and 6 of
    /// 7 from offset 0) landed on 508 = the clamped value; aligning the card
    /// bottom just above the bar would have given 193.
    func offset(revealing index: Int, from current: CGFloat) -> CGFloat {
        let clamped = min(maxOffset, max(0, current))
        if isFullyVisible(index, offset: clamped) { return clamped }
        return min(maxOffset, max(0, card(index).minY - top))
    }
}


/// Which grid cards are built (in the view tree), as a collection view keeps
/// only the cells near the screen: a card costs a full page of content laid
/// out and scaled, so a grid of 80 tabs never builds 80.
///
/// Bands are in screens around the visible rect: cards on screen are needed
/// at once, cards within `keep` screens are built ahead one per frame (the
/// nearest first), and a built card is released only past `release`
/// screens, so scrolling back and forth does not build a card again.
struct CardResidencyPlan: Equatable, Sendable {
    var keep: CGFloat = 3
    var release: CGFloat = 4

    /// What to change for the grid at scroll `offset` with `built` cards.
    struct Step: Equatable, Sendable {
        /// Unbuilt cards on screen (build now when the grid must show them).
        var visible: [Int] = []
        /// The nearest unbuilt card within the keep band (build next).
        var next: Int?
        /// Built cards past the release band.
        var release: [Int] = []
    }

    func step(layout: OverviewLayout, offset: CGFloat, isBuilt: (Int) -> Bool) -> Step {
        let h = layout.size.height
        let top = max(0, offset)
        let screen = (min: top, max: top + h)
        var step = Step()
        var best: (index: Int, distance: CGFloat)?
        for i in 0..<layout.count {
            let r = layout.card(i)
            let minY = r.minY, maxY = r.maxY + OverviewLayout.titleRow
            let distance = maxY < screen.min ? screen.min - maxY : minY > screen.max ? minY - screen.max : 0
            let built = isBuilt(i)
            if built {
                if distance > release * h { step.release.append(i) }
            } else if distance == 0 {
                step.visible.append(i)
            } else if distance <= keep * h, distance < (best?.distance ?? .infinity) {
                best = (i, distance)
            }
        }
        step.next = step.visible.first ?? best?.index
        return step
    }
}
