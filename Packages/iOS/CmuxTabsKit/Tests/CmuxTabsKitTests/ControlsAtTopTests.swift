@testable import CmuxTabsKit
#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif
import Testing

/// One toolbar at the top (`TabsKitTheme.Metrics.controlsEdge = .top`; Aziz 2026-12-03: "move the
/// toolbar to the top since a lot of tasks like the horizontal tabs rely on it"): the grid's New
/// and Done join its top row, and nothing is left at the bottom edge for the cards to clear.
struct OverviewControlsAtTopTests {
    private let size = CGSize(width: 402, height: 874)

    private func grid(top: Bool, count: Int = 7) -> OverviewLayout {
        OverviewLayout(size: size, safeTop: 62, safeBottom: 34, count: count, controlsAtTop: top)
    }

    /// New and Done: two 48 pt circles 8 pt apart, 20 pt from the trailing edge, in the row the
    /// host's Back and title use (4 pt under the safe area), above the first card.
    @Test func trailingGroupSharesTheTopRow() {
        let g = grid(top: true)
        let r = g.topTrailingRect
        #expect(r.maxX == size.width - 20)
        #expect(r.width == 2 * 48 + 8 && r.height == 48)
        // CGFloat on both sides: as a bare `62 + 4`, #expect types the right side Int and compares false.
        #expect(r.minY == CGFloat(62 + 4))
        #expect(r.maxY < g.card(0).minY)
        #expect(g.controlsRect == r)
        #expect(grid(top: false).controlsRect == grid(top: false).barRect)
    }

    /// No bottom bar: the cards run down to the home indicator, and a card just above it counts as shown.
    @Test func cardsReachTheBottomSafeArea() {
        let top = grid(top: true, count: 9), bottom = grid(top: false, count: 9)
        #expect(top.bottomLimit == size.height - 34)
        #expect(bottom.bottomLimit == bottom.barRect.minY)
        #expect(top.contentHeight < bottom.contentHeight)
        // The first rows are where they were: only the end of the scroll moves.
        #expect(top.card(0) == bottom.card(0) && top.card(8) == bottom.card(8))
        // A card whose title row ends between the bar's top and the home indicator is fully shown only without the bar.
        let offset = (0...2000).map(CGFloat.init).first { o in
            let r = bottom.screenFrame(6, offset: o)
            return r.maxY + OverviewLayout.titleRow > bottom.barRect.minY && r.maxY + OverviewLayout.titleRow <= top.bottomLimit
                && r.minY >= 62 + 4 + 48
        }
        if let offset {
            #expect(top.isFullyVisible(6, offset: offset))
            #expect(!bottom.isFullyVisible(6, offset: offset))
        }
    }
}

#if os(iOS)
/// The page's ‹ › dock with the controls at the top: one row under the bar, lined up with Back,
/// and the keyboard never moves it.
@MainActor
struct DockUnderTheTopBarTests {
    private let size = CGSize(width: 402, height: 874)
    private let safeTop: CGFloat = 62
    private let safeBottom: CGFloat = 34

    private var metrics: TabsKitTheme.Metrics {
        var m = TabsKitTheme.Metrics()
        m.barEdge = .top
        m.controlsEdge = .top
        return m
    }

    @Test func dockSitsUnderBack() {
        let m = metrics
        let bar = ToolbarLayout.make(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 0,
                                     bar: .expanded, editing: false, splitBack: false, labelWidth: 69)
        let dock = ToolbarLayout.dock(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 0)
        #expect(dock.minX == bar.back.minX)
        #expect(dock.minY == bar.back.maxY + m.gap)
        #expect(dock.height == bar.back.height)
        #expect(dock.width == m.control + m.forwardExtra)
        let typing = ToolbarLayout.dock(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 336)
        #expect(typing == dock)
    }

    /// The default keeps the thumb row: a top bar's dock rests on the bottom edge.
    @Test func defaultKeepsTheBottomThumbRow() {
        #expect(TabsKitTheme.Metrics().controlsEdge == .bottom)
        var m = metrics
        m.controlsEdge = .bottom
        let dock = ToolbarLayout.dock(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 0)
        #expect(dock.maxY == size.height - safeBottom)
        // A bottom bar ignores the setting.
        var b = TabsKitTheme.Metrics()
        b.controlsEdge = .top
        #expect(!b.controlsAtTop)
    }
}
#endif
