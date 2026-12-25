import CmuxNextBridge
import CoreGraphics
@testable import CmuxNextLayout
import Testing

/// RESIZE KEYS under the Shell style. Its strip keeps a gap between two columns and none at its two ends
/// (`LayoutStyle.stripOuterGap`), so one whole share stands for the strip plus a gap, not the strip less one. The
/// keyboard trade still counted it the old way: the widths it offered placed the divider half a point from the step it
/// had worked out (at 1200 pt the left column 658.0 pt wide where the step wanted 657.5), its own check of them refused
/// both pairs, and Resize Left / Right between two columns moved nothing.
struct KeyboardResizeShellColumnsTests {
    static let viewport = CGSize(width: 1200, height: 800)

    /// The strip of the Shell style, as `LayoutStyle.current` sets it: 5 pt between two columns, none at the ends.
    static var style: LayoutStyle {
        var style = LayoutStyle()
        style.shellIslands = true
        style.columnGap = 5
        return style
    }

    @Test func aPressBetweenTwoColumnsMovesOnlyTheirDividerByOneStep() throws {
        let style = Self.style
        #expect(style.stripGap == 5 && style.stripOuterGap == 0)
        let layout = ScreenLayout.columns([LayoutColumn(id: "c0", width: 0.5, root: .leaf("p0")),
                                           LayoutColumn(id: "c1", width: 0.5, root: .leaf("p1"))])
        let before = ScreenGeometry.compute(layout, viewport: Self.viewport, style: style)
        let shown = ShownResizeRange(geometry: before, style: style, stripOffset: 0)
        let left0 = try #require(before.columns["c0"]), right0 = try #require(before.columns["c1"])
        let step = Self.viewport.width * CGFloat(PaneResize.step)
        for direction in [LayoutDirection.right, .left] {
            guard case .columnTrade(let left, let leftWidth, let right, let rightWidth) =
                PaneResize.change(for: "p0", direction: direction, in: layout, shown: shown) else {
                Issue.record("Resize \(direction) between the two columns was refused")
                continue
            }
            let traded = layout.settingWidth(leftWidth, for: left).settingWidth(rightWidth, for: right)
            let after = ScreenGeometry.compute(traded, viewport: Self.viewport, style: style)
            let left1 = try #require(after.columns["c0"]), right1 = try #require(after.columns["c1"])
            let moved = left1.maxX - left0.maxX
            #expect(abs(abs(moved) - step) <= 1 && (moved > 0) == (direction == .right), "the divider moved \(moved) pt; a step is \(step)")
            #expect(abs(right1.minX - right0.minX - moved) < 0.001, "the two columns did not move their shared edge alike")
            #expect(left1.minX == left0.minX && right1.maxX == right0.maxX, "a column's far edge moved")
        }
    }
}
