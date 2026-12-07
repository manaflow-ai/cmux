import CoreGraphics
@testable import CmuxNextLayout
import Testing

/// `SplitGeometry` runs in cmux-layout-reducer (`split_geometry.rs`). These pin the frames the Swift
/// math gave, so a pinned FFI without the `layout_geometry_split_*` ops (every call nil) or a rounding
/// change shows here instead of as a 1-2 px row edge in the columns look (a stacked column whose
/// divider sits at y 431-432).
struct SplitGeometryRustParityTests {
    static var style: LayoutStyle {
        var style = LayoutStyle()
        style.minimumPaneContentSize = CGSize(width: 100, height: 80)
        style.panePadding = 0
        style.paneChromeHeight = 0
        style.dividerThickness = 1
        return style
    }

    /// The pinned FFI answers the ops; before the repin every call is nil and Swift draws from fallbacks.
    @Test func pinnedFFIServesSplitOps() {
        struct Request: Encodable { var node: SplitNode, style: SplitWire.Style }
        let node: SplitNode = .split("s", axis: .vertical, ratio: 0.5, a: .leaf("a"), b: .leaf("b"))
        let reply: SplitWire.Size? = LayoutRules.call("layout_geometry_split_minimum",
                                                      Request(node: node, style: SplitWire.Style(Self.style)))
        #expect(reply?.cgSize == CGSize(width: 100, height: 161))
    }

    /// Two stacked panes in an 863 pt column: the divider lands on y 431, the lower pane at 432.
    @Test func stackedColumnEdgesMatchSwift() {
        let node: SplitNode = .split("s", axis: .vertical, ratio: 0.5, a: .leaf("a"), b: .leaf("b"))
        let result = SplitGeometry.layout(node, in: CGRect(x: 271, y: 0, width: 404, height: 863), style: Self.style, scale: 2)
        #expect(result.panes["a"] == CGRect(x: 271, y: 0, width: 404, height: 431))
        #expect(result.panes["b"] == CGRect(x: 271, y: 432, width: 404, height: 431))
        #expect(result.dividers.map(\.frame) == [CGRect(x: 271, y: 431, width: 404, height: 1)])
        #expect(result.dividers.map(\.minimumA) == [80])
    }

    /// Fractional containers round the divider to a device pixel the way `firstExtent` did.
    @Test func fractionalContainerRoundsLikeSwift() {
        let node: SplitNode = .split("s", axis: .vertical, ratio: 1.0 / 3, a: .leaf("a"),
                                     b: .split("t", axis: .vertical, ratio: 0.5, a: .leaf("b"), b: .leaf("c")))
        let result = SplitGeometry.layout(node, in: CGRect(x: 0, y: 0.5, width: 400, height: 862.5), style: Self.style, scale: 2)
        // available 861.5: a = 287.17 rounds to 287; the inner split from 288.5 has 573.5, half is 286.75, rounds to 287.
        #expect(result.panes["a"] == CGRect(x: 0, y: 0.5, width: 400, height: 287))
        #expect(result.panes["b"] == CGRect(x: 0, y: 288.5, width: 400, height: 287))
        #expect(result.panes["c"] == CGRect(x: 0, y: 576.5, width: 400, height: 286.5))
        #expect(SplitGeometry.minimumSize(of: node, style: Self.style) == CGSize(width: 100, height: 242))
    }
}
