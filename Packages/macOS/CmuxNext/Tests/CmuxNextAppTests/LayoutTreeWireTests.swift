import CoreGraphics
import Testing
@testable import CmuxNextLayout

struct LayoutTreeWireTests {
    @Test
    func incrementalFramesMatchSwiftGeometry() throws {
        let style = LayoutStyle()
        let viewport = CGRect(x: 0, y: 0, width: 1201, height: 803)
        let root = SplitNode.split("root", axis: .horizontal, ratio: 0.42,
                                   a: .leaf("left"),
                                   b: .split("right", axis: .vertical, ratio: 0.63,
                                             a: .leaf("top"), b: .leaf("bottom")))
        let state = LayoutTreeWireState()
        let first = try #require(state.update(root: root, viewport: viewport, style: style, scale: 2))
        let baseline = ScreenGeometry.compute(.splits(root), viewport: viewport.size, style: style, scale: 2)
        let initial = try #require(first.reply.applying(to: baseline, viewport: viewport.size, seeded: first.seeded))
        #expect(initial.panes == baseline.panes)
        #expect(initial.dividers == baseline.dividers)

        let changedRoot = root.settingRatio(0.71, for: "right")
        let changed = try #require(state.update(root: changedRoot, viewport: viewport, style: style, scale: 2))
        let changedGeometry = try #require(changed.reply.applying(to: initial, viewport: viewport.size, seeded: changed.seeded))
        let expectedChanged = ScreenGeometry.compute(.splits(changedRoot), viewport: viewport.size, style: style, scale: 2)
        #expect(changedGeometry.panes == expectedChanged.panes)
        #expect(changedGeometry.dividers == expectedChanged.dividers)

        let resized = CGRect(x: 0, y: 0, width: 1403, height: 811)
        let resizedUpdate = try #require(state.update(root: changedRoot, viewport: resized, style: style, scale: 2))
        let resizedGeometry = try #require(resizedUpdate.reply.applying(to: changedGeometry, viewport: resized.size, seeded: resizedUpdate.seeded))
        let expectedResized = ScreenGeometry.compute(.splits(changedRoot), viewport: resized.size, style: style, scale: 2)
        #expect(resizedGeometry.panes == expectedResized.panes)
        #expect(resizedGeometry.dividers == expectedResized.dividers)
    }
}
