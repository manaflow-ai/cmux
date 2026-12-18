@testable import CmuxTabsKit
import CoreGraphics
import Testing

/// iPhone 17 Pro Max: 440 x 956 pt, 62 pt top / 34 pt bottom safe area.
private func proMax(count: Int) -> OverviewLayout {
    OverviewLayout(size: CGSize(width: 440, height: 956), safeTop: 62, safeBottom: 34, count: count)
}

struct OverviewLayoutTests {
    @Test func iPadKeepsTheSameCornerAndButtonPositionAtEveryGridWidth() {
        for width: CGFloat in [390, 744, 1032, 1376] {
            for count in [1, 2, 8] {
                let grid = OverviewLayout(size: CGSize(width: width, height: 1032), safeTop: 24, safeBottom: 20,
                                          count: count, safeLeading: width > 700 ? 320 : 0,
                                          wholePageCards: width > 700, adaptiveColumns: true)
                #expect(grid.cardRadius == 15)
                #expect(grid.closeInset(radius: grid.cardRadius, close: 22) == 4)
            }
        }
    }

    @Test func iPadReflowsPinsCardsAndZoomDestinationsWithTheDetail() {
        var grid = OverviewLayout(size: CGSize(width: 1180, height: 820), safeTop: 6, safeBottom: 20,
                                  count: 17, pinned: 4, safeLeading: 320, wholePageCards: true, adaptiveColumns: true)
        #expect(grid.columns == 3)
        #expect(grid.pinnedRows == 2)
        #expect(grid.rows == 5)
        #expect(grid.card(4).minX == 336)
        #expect(grid.card(6).maxX == 1164)
        #expect(grid.card(7).minY > grid.card(6).maxY)
        grid.safeLeading = 0
        #expect(grid.columns == 4)
        #expect(grid.pinnedRows == 1)
        #expect(grid.rows == 4)
        for i in 0..<grid.count {
            let offset = grid.offset(revealing: i, from: 0)
            #expect(grid.zoomEndpoint(i, contentOrigin: nil, fallbackOffset: offset) == grid.screenFrame(i, offset: offset))
            #expect(grid.card(i).minX >= 16 && grid.card(i).maxX <= 1164)
        }
        grid.size.width = 500
        #expect(grid.columns == 2)
        grid.size.width = 951
        grid.adaptiveColumns = false
        #expect(grid.columns == 2)
    }

    /// One tab: a larger centred card (device Pro Max 294.7 pt at x 72.7;
    /// simulator Pro 268 pt at x 66.7, top 122, bottom 500).
    @Test func loneTabIsALargerCentredCard() {
        let pro = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 1)
        let r = pro.card(0)
        #expect(r.width == 268 && r.minX == 67 && r.minY == 122)
        #expect(abs(r.maxY - 500) < 1)
        let max = proMax(count: 1).card(0)
        #expect(abs(max.width - 294.7) < 2 && abs(max.midX - 220) < 0.5)
        // Two tabs: back to columns.
        #expect(proMax(count: 2).card(0).width == 196)
    }

    /// Device screenshot (iPhone 17 Pro Max, 3x): 196 pt cards with a
    /// 15.2 pt continuous corner.
    @Test func proMaxCardCornerMatchesTheDevice() {
        let g = proMax(count: 2)
        #expect(g.cardWidth == 196)
        #expect(abs(g.cardRadius - 15.2) < 0.1)
    }

    /// Grid metrics measured on the device recordings.
    @Test func proMaxMetricsMatchSafari() {
        let g = proMax(count: 7)
        #expect(g.cardWidth == 196)
        #expect(abs(g.cardHeight - 276) < 0.5)
        #expect(g.card(0).origin == CGPoint(x: 16, y: 122))
        #expect(g.card(1).minX == 228)
        #expect(abs(g.card(5).minY - 752) < 0.5)
        // safari-scroll-into-view-device.mp4: fully scrolled, row 2 sits at 244.
        #expect(abs(g.maxOffset - 508) < 2)
    }

    /// The zoom endpoint is the card's frame converted to the screen at the
    /// grid's scroll offset, also for cards partly or wholly off screen.
    @Test(arguments: [0.0, 120, 315, 400, 508])
    func endpointIsTheCardsScreenFrame(offset: CGFloat) {
        let g = proMax(count: 7)
        for i in 0..<7 {
            let e = g.screenFrame(i, offset: offset)
            #expect(e == g.card(i).offsetBy(dx: 0, dy: -offset))
            #expect(e.size == CGSize(width: g.cardWidth, height: g.cardHeight))
        }
        // At offset 400 the first row is above the screen and the last row is
        // cut off by the bottom: frames still follow the content exactly.
        if offset == 400 {
            #expect(g.screenFrame(0, offset: 400).maxY < 0)
            #expect(!g.isFullyVisible(6, offset: 400))
        }
    }

    /// The endpoint goes through the grid's reported content origin (its
    /// actual scroll position), not a requested offset.
    @Test func endpointFollowsTheReportedContentOrigin() {
        let g = proMax(count: 8)
        // The grid could only scroll to 300 although 508 was requested.
        let e = g.zoomEndpoint(7, contentOrigin: CGPoint(x: 0, y: -300), fallbackOffset: 508)
        #expect(e == g.screenFrame(7, offset: 300))
        #expect(e.maxY > 956)  // off the bottom of the screen
        #expect(g.zoomEndpoint(0, contentOrigin: nil, fallbackOffset: 120) == g.screenFrame(0, offset: 120))
    }

    /// Recorded cases: index 5 and 6 of 7 from offset 0 both end at 508.
    @Test func revealMatchesTheRecording() {
        let g = proMax(count: 7)
        #expect(abs(g.offset(revealing: 5, from: 0) - g.maxOffset) < 0.5)
        #expect(abs(g.offset(revealing: 6, from: 0) - g.maxOffset) < 0.5)
        // Already fully visible: the offset is kept.
        #expect(g.offset(revealing: 2, from: 0) == 0)
        #expect(g.offset(revealing: 4, from: 508) == 508)
    }

    @Test func revealedCardIsFullyVisible() {
        let g = proMax(count: 24)
        for i in 0..<24 {
            for start in stride(from: 0.0, through: Double(g.maxOffset), by: 137) {
                let o = g.offset(revealing: i, from: CGFloat(start))
                #expect(o >= 0 && o <= g.maxOffset)
                #expect(g.isFullyVisible(i, offset: o), "card \(i) from \(start)")
            }
        }
    }

    @Test func revealScrollsUpToACardAboveTheScreen() {
        let g = proMax(count: 24)
        let o = g.offset(revealing: 2, from: 2000)
        #expect(abs(g.screenFrame(2, offset: o).minY - g.top) < 0.5)
    }

    /// Drag to reorder: the slot under the finger, gaps counting as the
    /// nearest card.
    @Test func slotUnderTheFinger() {
        let g = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 5)
        for i in 0..<5 {
            let c = g.card(i)
            #expect(g.slot(at: CGPoint(x: c.midX, y: c.midY)) == i)
        }
        #expect(g.slot(at: CGPoint(x: g.card(0).maxX + 4, y: g.card(0).midY)) == 0)
        #expect(g.slot(at: CGPoint(x: g.card(4).midX, y: g.card(4).maxY + 200)) == nil)
    }

    /// Safari, one pinned tab: a 177 x 30 capsule at (16, 122); the grid
    /// starts 16 pt below it, at 168.
    @Test func pinnedCapsulesSitAboveTheGrid() {
        let g = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 5, pinned: 1)
        #expect(g.card(0) == CGRect(x: 16, y: 122, width: 177, height: 30))
        #expect(g.card(1).minY == 168 && g.card(1).minX == 16)
        #expect(g.card(2).minX == 209)
        #expect(!g.isLone)
    }

    /// A card's content anchor (cardContentOffset) moves with the zoom: none
    /// full screen, all of it at the card's width, linear in between.
    @Test func cardAnchorFollowsTheZoomScale() {
        let g = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 5)
        #expect(g.cardAnchorFraction(402) == 0)
        #expect(g.cardAnchorFraction(g.cardWidth) == 1)
        #expect(abs(g.cardAnchorFraction((402 + g.cardWidth) / 2) - 0.5) < 1e-9)
        #expect(g.cardAnchorFraction(g.cardWidth - 20) == 1)
        // The page points a card shows: the page width at the card's aspect.
        #expect(abs(g.cardPageHeight - 402 * 249.3 / 177) < 1e-9)
    }

    /// A regular width and height (iPhone Duo's inner display): a card has the page's own aspect,
    /// so the page zooms into it whole, with no empty band under a near-square page beside the
    /// Workspaces list and no cut-off bottom of a tall one. A compact class keeps Safari's iPhone
    /// card even with `wholePageCards` off, whatever the page.
    @Test func aRegularPageZoomsIntoACardOfItsOwnShape() {
        for page in [CGSize(width: 590, height: 669), CGSize(width: 951, height: 669), CGSize(width: 349, height: 951),
                     CGSize(width: 669, height: 951)] {
            var g = OverviewLayout(size: page, safeTop: 24, safeBottom: 20, count: 5)
            #expect(abs(g.cardAspect - 249.3 / 177) < 1e-9)
            g.wholePageCards = true
            #expect(abs(g.cardAspect - page.height / page.width) < 1e-9)
            #expect(abs(g.cardPageHeight - page.height) < 1e-9)
            #expect(abs(g.card(0).height / g.card(0).width - page.height / page.width) < 1e-9)
            // The lone card too.
            g.count = 1
            #expect(abs(g.card(0).height / g.card(0).width - page.height / page.width) < 1e-9)
        }
        // An iPhone's page is unchanged.
        let phone = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 5)
        #expect(phone.card(0).origin == CGPoint(x: 16, y: 122) && phone.card(0).width == 177)
        #expect(abs(phone.card(0).height - 249.3) < 1e-9)
    }

    /// iPhone Duo's inner display in landscape (951 x 669 pt): the page runs under the floating
    /// Workspaces list (320 pt) and the side strip (84 pt), which are its side insets. A card is the
    /// band between them, the terminal's own frame (Aziz 2026-12-06: "the preview aspect ratio should
    /// be the same aspect ratio as the terminal's aspect ratio within the active detail view bounds"),
    /// and the zoom draws that band onto the card.
    @Test func aCardIsThePagesBandBetweenItsSideInsets() {
        for (leading, trailing) in [(CGFloat(320), CGFloat(84)), (0, 84), (0, 0)] {
            var g = OverviewLayout(size: CGSize(width: 951, height: 669), safeTop: 0, safeBottom: 20, count: 3,
                                   safeLeading: leading, safeTrailing: trailing, wholePageCards: true)
            let band = 951 - leading - trailing
            #expect(abs(g.cardAspect - 669 / band) < 1e-9)
            #expect(abs(g.card(0).height / g.card(0).width - 669 / band) < 1e-9)
            #expect(g.shownMinX == leading && g.shownWidth == band)
            // The card shows the page's whole height; its content (laid out at the page's size) reads
            // that height over the page's whole width.
            #expect(abs(g.cardPageHeight - 669) < 1e-9)
            #expect(abs(g.cardPageAspect - 669 / 951) < 1e-9)
            // The zoom's span: the whole page full screen, the band on the card, the band's leading
            // edge on the card's leading edge.
            let full = g.pageSpan(forWidth: 951)
            #expect(full.minX == 0 && full.width == 951)
            let onCard = g.pageSpan(forWidth: g.cardWidth)
            #expect(abs(onCard.minX - leading) < 1e-9 && abs(onCard.width - band) < 1e-9)
            let mid = g.pageSpan(forWidth: (951 + g.cardWidth) / 2)
            #expect(abs(mid.minX - leading / 2) < 1e-9 && abs(mid.width - (951 + band) / 2) < 1e-9)
            g.count = 1
            #expect(abs(g.card(0).height / g.card(0).width - 669 / band) < 1e-9)
        }
        // Not on a phone: the whole width, Safari's card.
        let phone = OverviewLayout(size: CGSize(width: 874, height: 402), safeTop: 0, safeBottom: 21, count: 3,
                                   safeLeading: 62, safeTrailing: 62)
        #expect(phone.shownMinX == 0 && phone.shownWidth == 874)
        let phoneSpan = phone.pageSpan(forWidth: phone.cardWidth)
        #expect(phoneSpan.minX == 0 && phoneSpan.width == 874)
        #expect(abs(phone.cardAspect - 249.3 / 177) < 1e-9 && abs(phone.cardPageAspect - 249.3 / 177) < 1e-9)
    }

    /// The Workspaces list over the page's leading inset (`coveredLeading`, its opaque ground): the
    /// zoom runs from what is seen of the page, past the list, to the card. The band's leading edge
    /// stays on the zooming rect's leading edge, so no empty page from under the list comes into view
    /// at the list's edge (it did by up to 150 points, 8 or 9 frames a zoom, before), and the rect's
    /// leading corners start square where the page meets the list.
    @Test func besideTheListTheZoomRunsFromWhatIsSeenOfThePage() {
        var g = OverviewLayout(size: CGSize(width: 951, height: 669), safeTop: 0, safeBottom: 20, count: 3,
                               safeLeading: 320, safeTrailing: 84, wholePageCards: true, coveredLeading: 320)
        #expect(g.seenRect == CGRect(x: 320, y: 0, width: 631, height: 669))
        #expect(abs(g.cardAnchorFraction(631)) < 1e-9 && abs(g.cardAnchorFraction(g.cardWidth) - 1) < 1e-9)
        for k in 0...20 {
            let width = g.cardWidth + (631 - g.cardWidth) * CGFloat(k) / 20
            let span = g.pageSpan(forWidth: width)
            #expect(abs(span.minX - 320) < 1e-9, "\(width)")
            #expect(span.width > 547 - 1e-9 && span.width < 631 + 1e-9, "\(width)")
        }
        let start = g.pageSpan(forWidth: 631)
        #expect(start.minX == 320 && start.width == 631)
        let onCard = g.pageSpan(forWidth: g.cardWidth)
        #expect(abs(onCard.width - 547) < 1e-9)

        let card = g.card(1)
        let zoom = { (progress: Double) in
            ZoomPresentation.make(phase: .animating, progress: progress, offset: .zero, full: g.seenRect, card: card,
                                  gridOrigin: .zero, screenRadius: 55, cardRadius: g.cardRadius, settledPageRadius: 0,
                                  leadingScreenRadius: 0, variant: .safari)
        }
        #expect(zoom(0).rect == g.seenRect && zoom(0).leadingRadius == 0 && zoom(0).radius == 55)
        #expect(abs(zoom(1).leadingRadius - g.cardRadius) < 1e-9 && abs(zoom(1).radius - g.cardRadius) < 1e-9)
        #expect(zoom(0.5).leadingRadius > 0 && zoom(0.5).leadingRadius < g.cardRadius)

        // The list hidden: the whole page, and the screen's corners, as before.
        g.coveredLeading = 0
        #expect(g.seenRect == CGRect(x: 0, y: 0, width: 951, height: 669))
        let full = g.pageSpan(forWidth: 951)
        #expect(full.minX == 0 && full.width == 951)
        let plain = ZoomPresentation.make(phase: .animating, progress: 0.3, offset: .zero, full: g.seenRect, card: card,
                                          gridOrigin: .zero, screenRadius: 55, cardRadius: g.cardRadius,
                                          settledPageRadius: 0, variant: .safari)
        #expect(plain.leadingRadius == plain.radius)
    }

    /// The close button: Safari's 4 pt from the card's top and trailing edges on every iPhone card
    /// (also the lone card and a Pro Max's rounder corner); on the inner display's larger cards it
    /// stays concentric with the rounder corner (Aziz 2026-12-06: "the margins around the x of the
    /// tab preview look wrong and too small, make it consistent with iPhone").
    @Test func theCloseButtonNestsInTheCardsCorner() {
        for count in [1, 2, 7] {
            for width in [CGFloat(402), 440] {
                let phone = OverviewLayout(size: CGSize(width: width, height: 900), safeTop: 62, safeBottom: 34, count: count)
                #expect(phone.closeInset(radius: phone.cardRadius, close: 22) == 4)
                #expect(phone.closeInset(radius: 55, close: 22) == 4)
            }
        }
        let duo = OverviewLayout(size: CGSize(width: 951, height: 669), safeTop: 0, safeBottom: 20, count: 3,
                                 safeTrailing: 84, wholePageCards: true)
        #expect(duo.cardRadius > 30)
        #expect(abs(duo.closeInset(radius: duo.cardRadius, close: 22) - (duo.cardRadius - 11)) < 1e-9)
        // A corner a 22 pt circle already nests in at 4 pt keeps 4.
        #expect(duo.closeInset(radius: 13.7, close: 22) == 4)
    }

    /// The bars' bands the grid scrolls under (T29, Aziz 2026-12-05: "affected by top and
    /// bottom boundaries"): the top band ends where the first row starts and the bottom band
    /// starts where the last row stops, so a resting grid has no card under either.
    @Test func edgeBandsMeetTheFirstAndLastRows() {
        let g = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 173)
        #expect(g.topEdgeBand == g.card(0).minY)
        #expect(g.topEdgeBand == 122)
        let last = g.card(172).maxY + OverviewLayout.titleRow
        // Scrolled to the end, the last title row ends where the bottom band starts.
        #expect(abs((last - g.maxOffset) - (g.size.height - g.bottomEdgeBand)) < 0.5)
        #expect(g.size.height - g.bottomEdgeBand == g.barRect.minY - 12)
    }

    /// The live page (the active card, drawn above the grid) fades into the bars as the scroll
    /// edge softens the other cards: no cut at a line, all of it at rest between the bars, and
    /// none of the fade on the page or partway with the zoom.
    @Test func livePageFadesIntoTheBarsWithoutACut() {
        let g = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 20)
        // On the page: all of it, everywhere.
        for y in stride(from: CGFloat(0), through: 874, by: 1) { #expect(g.pageAlpha(atY: y, shown: 0) == 1) }
        // On the grid: all of it between the bars (rows at rest), none under the top row and the bar.
        #expect(g.pageAlpha(atY: g.topEdgeBand, shown: 1) == 1)
        #expect(g.pageAlpha(atY: g.size.height - g.bottomEdgeBand, shown: 1) == 1)
        #expect(g.pageAlpha(atY: 90, shown: 1) == 0)
        #expect(g.pageAlpha(atY: g.barRect.midY, shown: 1) == 0)
        // No step: one point never changes it by more than 1 / edgeFade.
        var previous = g.pageAlpha(atY: 0, shown: 1)
        for y in stride(from: CGFloat(0.5), through: 874, by: 0.5) {
            let a = g.pageAlpha(atY: y, shown: 1)
            #expect(abs(a - previous) <= 0.5 / OverviewLayout.edgeFade + 1e-9, "a step at y \(y)")
            previous = a
        }
        // Halfway through the zoom, halfway faded.
        #expect(abs(g.pageAlpha(atY: g.barRect.midY, shown: 0.5) - 0.5) < 1e-9)
        // The mask's stops are the same function.
        for stop in g.pageFadeStops(shown: 1) {
            #expect(abs(stop.alpha - g.pageAlpha(atY: stop.location * 874, shown: 1)) < 1e-9)
        }
        let locations = g.pageFadeStops(shown: 1).map { $0.location }
        #expect(locations == locations.sorted())
    }

    /// Under a host's navigation bar the grid starts below the bar where the bar runs past the
    /// grid's top row. iPhone Duo's inner display in landscape: the window's top inset is 0 (the
    /// status bar is in the side strip) and the bar with the workspace's title and subtitle ends
    /// at 82 pt, so the first row starts at 88, not 60 under the subtitle. On iPhone the bar ends
    /// within the row, portrait and landscape, and nothing moves: not the first row, not the band,
    /// and not which cards count as fully on screen at any scroll offset.
    @Test func gridStartsBelowAHostBar() {
        let duo = OverviewLayout(size: CGSize(width: 951, height: 669), safeTop: 0, safeBottom: 20, count: 4,
                                 safeLeading: 320, safeTrailing: 84, wholePageCards: true, barBottom: 82)
        #expect(duo.card(0).minY == 88)
        #expect(duo.topEdgeBand == 88)
        #expect(!duo.isFullyVisible(0, offset: 10))
        let pinned = OverviewLayout(size: CGSize(width: 951, height: 669), safeTop: 0, safeBottom: 20, count: 4, pinned: 2,
                                    safeLeading: 320, safeTrailing: 84, wholePageCards: true, barBottom: 82)
        #expect(pinned.pinnedTop == 88)
        // iPhone 17 Pro portrait (bar 54 pt under a 62 pt top) and landscape (no top inset, a
        // compact bar), against the same layout without a bar.
        let phones: [(CGSize, CGFloat, CGFloat, CGFloat)] = [
            (CGSize(width: 402, height: 874), 62, 34, 62 + 54),
            (CGSize(width: 874, height: 402), 0, 21, 44),
            (CGSize(width: 874, height: 402), 0, 21, 54),
        ]
        for (size, top, bottom, bar) in phones {
            let withBar = OverviewLayout(size: size, safeTop: top, safeBottom: bottom, count: 9, barBottom: bar)
            let plain = OverviewLayout(size: size, safeTop: top, safeBottom: bottom, count: 9)
            #expect(withBar.card(0) == plain.card(0))
            #expect(withBar.topEdgeBand == plain.topEdgeBand)
            for offset in stride(from: CGFloat(0), through: 400, by: 0.5) {
                for i in 0..<9 {
                    #expect(withBar.isFullyVisible(i, offset: offset) == plain.isFullyVisible(i, offset: offset))
                }
            }
        }
    }

    // MARK: Card shapes (`TabsKitCardShape`)

    /// Safari's shape is what the grid had before the shapes: nothing in it moves.
    @Test func safarisShapeIsTheGridAsItWas() {
        var g = proMax(count: 6)
        let before = (0..<6).map { g.card($0) }
        g.shape = .safari
        g.chromeTop = 110
        g.chromeBottom = 136
        #expect((0..<6).map { g.card($0) } == before)
        #expect(g.shownMinY == 0)
        #expect(abs(g.cardPageAspect - 249.3 / 177) < 1e-9)
        #expect(!g.pageSizedCards)
    }

    /// A card between the bars has the shape of what it shows, so the page reaches it at one
    /// scale: the card's width over the page's is its height over the page's content.
    @Test func aCardBetweenTheBarsHasItsContentsShape() {
        var g = proMax(count: 6)
        g.shape = .viewport
        g.chromeTop = 110
        g.chromeBottom = 136
        #expect(g.shownMinY == 110)
        #expect(abs(g.cardPageHeight - 710) < 1e-9)
        #expect(abs(g.cardPageBottom - 820) < 1e-9)
        let card = g.card(0)
        #expect(abs(card.height / card.width - 710.0 / 440) < 1e-9)
        #expect(abs(card.width / 440 - card.height / 710) < 1e-9)
        // What a card's content is told it shows: down to the card's bottom edge, from the page's top.
        #expect(abs(g.cardPageAspect - 820.0 / 440) < 1e-9)
        #expect(g.pageSizedCards)
        #expect(g.columns == 2)
        // Two rows are whole above the bottom bar, as with Safari's card.
        #expect(g.isFullyVisible(3, offset: 0))
    }

    /// The whole screen: the card is the page's shape and leaves nothing out.
    @Test func aCardOfTheWholeScreenIsThePagesShape() {
        for (shape, columns) in [(TabsKitCardShape.page, 2), (.pageThree, 3)] {
            var g = proMax(count: 7)
            g.shape = shape
            g.chromeTop = 110
            g.chromeBottom = 136
            #expect(g.columns == columns)
            #expect(g.shownMinY == 0)
            #expect(abs(g.cardAspect - 956.0 / 440) < 1e-9)
            #expect(abs(g.cardPageBottom - 956) < 1e-9)
            // Every card is inside the margins and the columns do not overlap.
            for i in 0..<7 {
                let r = g.card(i)
                #expect(r.minX >= 16 && r.maxX <= 440 - 16)
                if i % columns > 0 { #expect(r.minX >= g.card(i - 1).maxX + 15) }
            }
        }
    }

    /// Bars measured wrong (larger than the page) still leave a card: never under a third of the page.
    @Test func aCardBetweenTheBarsIsNeverEmpty() {
        var g = proMax(count: 2)
        g.shape = .viewport
        g.chromeTop = 900
        g.chromeBottom = 900
        #expect(g.cardPageHeight >= 956.0 / 3 - 1e-9)
        #expect(g.shownMinY <= 956.0 / 3 + 1e-9)
        #expect(g.cardPageBottom <= 956)
    }

    /// In a regular width and height the card is the page's band: between the bars it leaves out
    /// the bars' bands of that band too.
    @Test func aRegularCardBetweenTheBarsKeepsItsBand() {
        var g = OverviewLayout(size: CGSize(width: 951, height: 669), safeTop: 24, safeBottom: 20, count: 5,
                               safeLeading: 320, wholePageCards: true)
        g.shape = .viewport
        g.chromeTop = 78
        g.chromeBottom = 91
        #expect(g.shownMinX == 320)
        #expect(abs(g.cardPageHeight - 500) < 1e-9)
        #expect(abs(g.cardAspect - 500.0 / 631) < 1e-9)
    }
}
