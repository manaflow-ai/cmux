#if os(iOS)
@testable import CmuxTabsKit
#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif
import Testing

/// The page's ‹ › dock (`TabsKitHistoryStyle.dock`) is the bottom toolbar's row: lined up with
/// Back, the bar's height, one row above the bar.
@MainActor
struct ToolbarDockLayoutTests {
    private let size = CGSize(width: 402, height: 874)
    private let safeBottom: CGFloat = 34

    @Test func dockLinesUpWithTheBar() {
        let m = TabsKitTheme.Metrics()
        let bar = ToolbarLayout.make(metrics: m, size: size, safeBottom: safeBottom, keyboard: 0, bar: .expanded,
                                     editing: false, splitBack: false, labelWidth: 69)
        let dock = ToolbarLayout.dock(metrics: m, size: size, safeBottom: safeBottom)
        #expect(dock.minX == bar.back.minX)
        #expect(dock.height == bar.back.height)
        #expect(dock.width == m.control + m.forwardExtra)
        #expect(dock.maxY == bar.back.minY - m.gap)
    }
}
#endif
