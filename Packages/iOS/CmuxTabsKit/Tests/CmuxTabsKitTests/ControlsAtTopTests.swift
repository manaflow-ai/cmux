@testable import CmuxTabsKit
#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif
import Testing

#if os(iOS)
/// One toolbar at the top (`TabsKitTheme.Metrics.controlsEdge = .top`; Aziz 2026-12-03: "move the
/// toolbar to the top since a lot of tasks like the horizontal tabs rely on it"): the page's ‹ ›
/// dock rests one row under the bar, lined up with Back, and the keyboard never moves it. The
/// grid's bottom bar is not the setting's: GridBottomBarUITests pins it in both placements.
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
