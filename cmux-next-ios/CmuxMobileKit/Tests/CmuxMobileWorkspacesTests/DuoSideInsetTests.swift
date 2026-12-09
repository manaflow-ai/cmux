import CoreGraphics
import Testing

// TabsKit's chrome layout is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
@testable import CmuxTabsKit

/// iPhone Duo puts a vertical bar on one side of the screen, which arrives as a one-sided side
/// safe-area inset: trailing on the closed display (466 x 678 pt) and in landscape, leading for
/// the left app in Split View. The workspace's chrome (the toolbar, the paged strip, the grid, the
/// quick slide, the page menu) keeps every control between the two insets, each side read on its
/// own; with no side insets (every other iPhone) every frame is the one it was before.
@MainActor
@Suite struct DuoSideInsetTests {
    /// The closed display.
    static let closed = CGSize(width: 466, height: 678)
    /// The bar on the trailing edge (closed, landscape) and on the leading edge (Split View, left app).
    static let insetPairs: [(leading: CGFloat, trailing: CGFloat)] = [(0, 84), (84, 0)]

    private func metrics(_ edge: TabsKitBarEdge, controls: TabsKitBarEdge = .bottom) -> TabsKitTheme.Metrics {
        var m = TabsKitTheme.Metrics()
        m.barEdge = edge
        m.controlsEdge = controls
        return m
    }

    /// `rect` lies in the band between the insets on a screen `width` wide.
    private func inBand(_ rect: CGRect, width: CGFloat, leading: CGFloat, trailing: CGFloat) -> Bool {
        rect.minX >= leading - 0.001 && rect.maxX <= width - trailing + 0.001
    }

    /// Every bar state a page shows: expanded, collapsed, editing with and without the keyboard.
    /// Nil insets: the call every caller made before side insets existed.
    private func toolbarStates(_ m: TabsKitTheme.Metrics, size: CGSize, leading: CGFloat? = nil,
                               trailing: CGFloat? = nil) -> [ToolbarLayout] {
        var out: [ToolbarLayout] = []
        for bar in [ChromeState.Bar.expanded, .collapsed] {
            for (editing, keyboard) in [(false, CGFloat(0)), (true, 0), (true, 300)] {
                for splitBack in [false, true] {
                    if let leading, let trailing {
                        out.append(ToolbarLayout.make(metrics: m, size: size, safeTop: 24, safeBottom: 20, keyboard: keyboard,
                                                      bar: bar, editing: editing, splitBack: splitBack, labelWidth: 69,
                                                      safeLeading: leading, safeTrailing: trailing))
                    } else {
                        out.append(ToolbarLayout.make(metrics: m, size: size, safeTop: 24, safeBottom: 20, keyboard: keyboard,
                                                      bar: bar, editing: editing, splitBack: splitBack, labelWidth: 69))
                    }
                }
            }
        }
        return out
    }

    // MARK: Toolbar (B1, B2)

    @Test(arguments: [TabsKitBarEdge.bottom, .top])
    func toolbarControlsStayBetweenTheSideInsets(edge: TabsKitBarEdge) {
        let m = metrics(edge)
        for pair in Self.insetPairs {
            for layout in toolbarStates(m, size: Self.closed, leading: pair.leading, trailing: pair.trailing) {
                for rect in [layout.back, layout.capsule, layout.right, layout.stripFrame(metrics: m)] {
                    #expect(inBand(rect, width: Self.closed.width, leading: pair.leading, trailing: pair.trailing),
                            "\(edge) \(pair): \(rect)")
                }
            }
        }
    }

    /// Closed display, bar on the trailing edge: Tabs sat at x 384...432, inside the bar from 382.
    @Test func closedDisplayTabsButtonLeavesTheBar() {
        let layout = ToolbarLayout.make(metrics: metrics(.top), size: Self.closed, safeTop: 24, safeBottom: 20, keyboard: 0,
                                        bar: .expanded, editing: false, splitBack: false, labelWidth: 69,
                                        safeTrailing: 84)
        #expect(layout.right.maxX == 466 - 84 - TabsKitTheme.Metrics().topSideInset)
        #expect(layout.back.minX == TabsKitTheme.Metrics().topSideInset)
    }

    @Test(arguments: [TabsKitBarEdge.bottom, .top])
    func toolbarWithoutSideInsetsIsUnchanged(edge: TabsKitBarEdge) {
        let m = metrics(edge)
        for size in [CGSize(width: 402, height: 874), CGSize(width: 375, height: 812), Self.closed] {
            #expect(toolbarStates(m, size: size) == toolbarStates(m, size: size, leading: 0, trailing: 0))
        }
        // The shipped top bar on a 402 pt iPhone, as before: Back and Tabs `topSideInset` from the edges.
        let m0 = TabsKitTheme.Metrics()
        let top = ToolbarLayout.make(metrics: metrics(.top), size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34,
                                     keyboard: 0, bar: .expanded, editing: false, splitBack: false, labelWidth: 69,
                                     safeLeading: 0, safeTrailing: 0)
        #expect(top.back.minX == m0.topSideInset)
        #expect(top.right.maxX == 402 - m0.topSideInset)
        // And the bottom bar: Back and Tabs `sideInset` from the edges.
        let bottom = ToolbarLayout.make(metrics: metrics(.bottom), size: CGSize(width: 402, height: 874), safeTop: 62,
                                        safeBottom: 34, keyboard: 0, bar: .expanded, editing: false, splitBack: false,
                                        labelWidth: 69, safeLeading: 0, safeTrailing: 0)
        #expect(bottom.back.minX == m0.sideInset)
        #expect(bottom.right.maxX == 402 - m0.sideInset)
    }

    @Test func historyDockStaysBetweenTheSideInsets() {
        for controls in [TabsKitBarEdge.bottom, .top] {
            for edge in [TabsKitBarEdge.bottom, .top] {
                let m = metrics(edge, controls: controls)
                let plain = ToolbarLayout.dock(metrics: m, size: Self.closed, safeTop: 24, safeBottom: 20, keyboard: 0)
                #expect(ToolbarLayout.dock(metrics: m, size: Self.closed, safeTop: 24, safeBottom: 20, keyboard: 0, safeLeading: 0) == plain)
                let led = ToolbarLayout.dock(metrics: m, size: Self.closed, safeTop: 24, safeBottom: 20, keyboard: 0, safeLeading: 84)
                #expect(led == plain.offsetBy(dx: 84, dy: 0))
                #expect(inBand(led, width: Self.closed.width, leading: 84, trailing: 0))
            }
        }
    }

    // MARK: Grid (A3, A4, B3)

    @Test(arguments: [1, 2, 5, 6])
    func gridCardsStayBetweenTheSideInsets(count: Int) {
        for pair in Self.insetPairs {
            for pinned in [0, 2] where pinned < count {
                let grid = OverviewLayout(size: Self.closed, safeTop: 24, safeBottom: 20, count: count, pinned: pinned,
                                          safeLeading: pair.leading, safeTrailing: pair.trailing)
                for i in 0..<count {
                    #expect(inBand(grid.card(i), width: Self.closed.width, leading: pair.leading + OverviewLayout.gridInset,
                                   trailing: pair.trailing + OverviewLayout.gridInset), "\(pair) card \(i) of \(count)")
                }
                // The grid's bars (More, Done, + and the count) sit in the band.
                #expect(grid.bandMinX == pair.leading)
                #expect(grid.bandMaxX == Self.closed.width - pair.trailing)
                // Two columns with the same gutter as the screen's edges, inside the band.
                if count - pinned > 1 {
                    let left = grid.card(pinned), right = grid.card(pinned + 1)
                    #expect(left.minX == pair.leading + 16)
                    #expect(right.maxX == Self.closed.width - pair.trailing - 16)
                }
            }
        }
    }

    @Test func gridWithoutSideInsetsIsUnchanged() {
        let size = CGSize(width: 402, height: 874)
        for count in [1, 2, 7] {
            let before = OverviewLayout(size: size, safeTop: 62, safeBottom: 34, count: count)
            let after = OverviewLayout(size: size, safeTop: 62, safeBottom: 34, count: count, safeLeading: 0, safeTrailing: 0)
            #expect((0..<count).map(before.card) == (0..<count).map(after.card))
            #expect(before.barRect == after.barRect)
            #expect(after.bandMinX == 0 && after.bandMaxX == 402 && after.bandMidX == 201)
        }
        // The measured Safari grid: 177 pt columns, 16 pt in, the right column at 209.
        let grid = OverviewLayout(size: size, safeTop: 62, safeBottom: 34, count: 6)
        #expect(grid.columnWidth == 177)
        #expect(grid.card(0).minX == 16)
        #expect(grid.card(1).minX == 209)
        // A lone card: two thirds of the screen, centred.
        let lone = OverviewLayout(size: size, safeTop: 62, safeBottom: 34, count: 1)
        #expect(lone.card(0) == CGRect(x: (402 - 268) / 2, y: lone.top, width: 268, height: 268 * OverviewLayout.safariCardAspect))
    }

    // MARK: Quick slide (A5, A6)

    private func quickSlide(_ size: CGSize, leading: CGFloat, trailing: CGFloat, count: Int = 12) -> QuickSlideGeometry {
        let bar = ToolbarLayout.make(metrics: metrics(.top), size: size, safeTop: 24, safeBottom: 20, keyboard: 0, bar: .expanded,
                                     editing: false, splitBack: false, labelWidth: 69, safeLeading: leading, safeTrailing: trailing)
        return QuickSlideGeometry(size: size, strip: bar.stripFrame(metrics: metrics(.top)), count: count,
                                  railBottom: size.height - 120, dropBottom: size.height - 40,
                                  safeLeading: leading, safeTrailing: trailing)
    }

    @Test func quickSlideStaysBetweenTheSideInsets() {
        for pair in Self.insetPairs {
            let g = quickSlide(Self.closed, leading: pair.leading, trailing: pair.trailing)
            let width = Self.closed.width
            #expect(inBand(g.railFrame, width: width, leading: pair.leading, trailing: pair.trailing))
            #expect(inBand(g.dropGrid.frame, width: width, leading: pair.leading + 12, trailing: pair.trailing + 12))
            for i in 0..<12 {
                #expect(inBand(g.dropGrid.tile(i), width: width, leading: pair.leading, trailing: pair.trailing))
            }
            // The dock's viewport runs 16 pt in from each side of the band, so its last tab scrolls clear of the bar.
            let dock = g.dockScroll
            #expect(dock.start == pair.leading + 16)
            #expect(dock.start + dock.viewport == width - pair.trailing - 16)
            // The edge scroll's zones run in from the band's edges: a finger on the bar scrolls at full depth.
            #expect(QuickSlideEdgeScroll.depth(finger: pair.leading + 1, width: width, leading: pair.leading,
                                               trailing: pair.trailing) < -0.9)
            #expect(QuickSlideEdgeScroll.depth(finger: width - pair.trailing - 1, width: width, leading: pair.leading,
                                               trailing: pair.trailing) > 0.9)
            #expect(QuickSlideEdgeScroll.depth(finger: pair.leading + (width - pair.leading - pair.trailing) / 2, width: width,
                                               leading: pair.leading, trailing: pair.trailing) == 0)
            // The docked preview card is kept 12 pt inside the band at either end of the row.
            for focus in [CGFloat(0), width] {
                let card = QuickSlideLanding.dockedCard(focus: focus, top: 200, card: g.dockCardSize, screenWidth: width,
                                                        bottom: 660, open: 1, safeLeading: pair.leading, safeTrailing: pair.trailing)
                #expect(inBand(card, width: width, leading: pair.leading + 12, trailing: pair.trailing + 12))
            }
        }
    }

    @Test func quickSlideWithoutSideInsetsIsUnchanged() {
        let size = CGSize(width: 402, height: 874)
        let g = quickSlide(size, leading: 0, trailing: 0)
        #expect(g.railFrame.minX == 402 - QuickSlideGeometry.railWidth)
        #expect(g.dropGrid.frame.minX == 12 && g.dropGrid.frame.width == 402 - 24)
        #expect(g.dockScroll.start == 16 && g.dockScroll.viewport == 402 - 32)
        for x in stride(from: CGFloat(0), through: 402, by: 7) {
            #expect(QuickSlideEdgeScroll.depth(finger: x, width: 402, leading: 0, trailing: 0)
                    == QuickSlideEdgeScroll.depth(finger: x, width: 402))
        }
        let card = CGSize(width: 185, height: 400)
        for focus in [CGFloat(0), 120, 201, 402] {
            #expect(QuickSlideLanding.dockedCard(focus: focus, top: 218, card: card, screenWidth: 402, bottom: 858, open: 1,
                                                 safeLeading: 0, safeTrailing: 0)
                    == QuickSlideLanding.dockedCard(focus: focus, top: 218, card: card, screenWidth: 402, bottom: 858, open: 1))
        }
    }

    // MARK: Page menu (A7)

    @Test func pageMenuStaysBetweenTheSideInsets() {
        let anchor = CGRect(x: 300, y: 600, width: 120, height: 48)
        for pair in Self.insetPairs {
            let r = PageMenu.capsule(from: anchor, screenWidth: 466, menuWidth: 250, safeLeading: pair.leading,
                                     safeTrailing: pair.trailing)
            #expect(r.minX >= pair.leading + 8)
            #expect(r.minX + 250 <= 466 - pair.trailing - 8)
        }
        // No side insets: as before.
        #expect(PageMenu.capsule(from: anchor, screenWidth: 402, menuWidth: 250, safeLeading: 0, safeTrailing: 0)
                == PageMenu.capsule(from: anchor, screenWidth: 402, menuWidth: 250))
        #expect(PageMenu.capsule(from: anchor, screenWidth: 402, menuWidth: 250).minX == CGFloat(402 - 250 - 8))
    }
}
#endif
