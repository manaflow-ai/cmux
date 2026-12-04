#if os(iOS)
import CoreGraphics
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Engine B's geometry (`BLayoutIndex`) and its off-main drawing (`BRasterizer`): rows found by binary
/// search, tops summed again only from the row that changed, and the anchor that keeps the row being
/// read in place when rows land above it.
@MainActor @Suite struct EngineBLayoutTests {
    static func index(_ heights: [CGFloat], gap: CGFloat = 10) -> BLayoutIndex {
        let index = BLayoutIndex()
        index.trailingGap = 24
        index.reset(ids: heights.indices.map { "r\($0)" }, gaps: heights.map { _ in gap }, heights: heights)
        return index
    }

    @Test func topsAreGapsPlusHeightsAbove() {
        let index = Self.index([100, 50, 200])
        #expect(index.top(at: 0) == 10)
        #expect(index.top(at: 1) == 120)
        #expect(index.top(at: 2) == 180)
        let content: CGFloat = 10 + 100 + 10 + 50 + 10 + 200 + 24
        #expect(index.contentHeight == content)
        #expect(index.top(of: "r2") == 180)
        #expect(index.height(of: "r1") == 50)
    }

    @Test func rowsInABandAreFoundByTheirEdges() {
        let index = Self.index([100, 50, 200])
        // r0 spans 10..110, r1 120..170, r2 180..380.
        #expect(index.rows(from: 0, to: 5) == 0..<0)
        #expect(index.rows(from: 0, to: 11) == 0..<1)
        #expect(index.rows(from: 110, to: 121) == 1..<2)
        #expect(index.rows(from: 115, to: 400) == 1..<3)
        #expect(index.rows(from: 500, to: 900).isEmpty)
        #expect(index.firstRow(bottomAfter: 169) == 1)
        #expect(index.firstRow(bottomAfter: 170) == 2)
    }

    @Test func aGrowingRowMovesOnlyTheRowsBelowIt() {
        let index = Self.index([100, 50, 200])
        let delta = index.setHeight(80, at: 1)
        #expect(delta == 30)
        #expect(index.top(at: 0) == 10)
        #expect(index.top(at: 1) == 120)
        #expect(index.top(at: 2) == 210)
        #expect(index.setHeight(80, at: 1) == 0)
    }

    @Test func olderRowsLandingAboveKeepTheReadRowInPlace() {
        let index = Self.index([100, 50, 200])
        // The reader's view starts at y = 150: inside r1. Two older rows land above it: 300 + 40 and a gap each.
        let offset: CGFloat = 150
        let anchor = index.anchor(below: offset)
        #expect(anchor == BAnchor(id: "r1", top: 120))
        index.reset(ids: ["o0", "o1", "r0", "r1", "r2"], gaps: [10, 10, 10, 10, 10], heights: [300, 40, 100, 50, 200])
        let moved = (index.top(of: "r1") ?? 0) - (anchor?.top ?? 0)
        #expect(moved == 360)
        // The same row is under the reader after the offset moves by as much.
        #expect(index.anchor(below: offset + moved)?.id == "r1")
    }

    @Test func aRowResetInPlaceKeepsTheRowsAboveSummed() {
        let index = Self.index([100, 50, 200])
        index.reset(ids: ["r0", "r1", "r2", "r3"], gaps: [10, 10, 10, 10], heights: [100, 50, 260, 30])
        let top3: CGFloat = 10 + 100 + 10 + 50 + 10 + 260 + 10
        #expect(index.top(at: 3) == top3)
        #expect(index.row(of: "r3") == 3)
        index.reset(ids: ["r0", "r2"], gaps: [10, 10], heights: [100, 260])
        #expect(index.row(of: "r1") == nil)
        #expect(index.top(of: "r2") == 120)
        let shrunk: CGFloat = 10 + 100 + 10 + 260 + 24
        #expect(index.contentHeight == shrunk)
    }

    @Test func anEmptyIndexHasNoContent() {
        let index = BLayoutIndex()
        #expect(index.contentHeight == 0)
        #expect(index.anchor(below: 0) == nil)
        #expect(index.rows(from: 0, to: 1000).isEmpty)
    }

    /// The placeholder is the final size: a drawn row's raster is exactly its layout's height, in
    /// tiles that cover it with no gap, drawn off the main thread.
    @Test func rasterTilesCoverTheRowExactly() async {
        let text = NSAttributedString(string: String(repeating: "A line of a long answer. ", count: 200),
                                      attributes: [.font: UIFont.systemFont(ofSize: 17), .foregroundColor: UIColor.label])
        let height = ChatNativeLayout.measure(text, width: 350).height
        var drawn = ChatNativeLayout.Drawn()
        drawn.texts = [ChatNativeLayout.Text(text: text, frame: CGRect(x: 0, y: 0, width: 350, height: height))]
        let request = BRasterRequest(style: .light, category: .large, scale: 3, width: 390, margin: 20)
        let layout = ChatNativeLayout(content: .drawn(drawn), height: height)
        let raster = await Task.detached {
            guard case .drawn(let drawn) = layout.content else { return nil as BRaster? }
            return BRasterizer.render(drawn, height: layout.height, request: request)
        }.value
        let tiles = raster?.tiles ?? []
        #expect(height > BRasterizer.tileHeight)
        #expect(tiles.count == Int((height / BRasterizer.tileHeight).rounded(.up)))
        #expect(tiles.first?.rect.minY == 0)
        #expect(abs((tiles.last?.rect.maxY ?? 0) - height) < 0.01)
        for (above, below) in zip(tiles, tiles.dropFirst()) { #expect(above.rect.maxY == below.rect.minY) }
        #expect(tiles.allSatisfy { $0.image.width == 390 * 3 })
    }

    @Test func aCancelledJobDrawsNothing() {
        let flag = BFlag()
        flag.cancel()
        var drawn = ChatNativeLayout.Drawn()
        drawn.rule = CGRect(x: 0, y: 4, width: 300, height: 1)
        let request = BRasterRequest(style: .dark, category: .large, scale: 2, width: 340, margin: 20)
        #expect(BRasterizer.render(drawn, height: 9, request: request, flag: flag) == nil)
    }

    /// Spot draws fill the guarded region and eviction measures distance from it, so a held row (a
    /// jump's spring, the follow animation) counts as on screen and its pixels are never dropped.
    @Test func theGuardedRegionTakesTheScreenAndEveryHold() {
        let view = BListView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        view.contentSize = CGSize(width: 390, height: 10_000)
        view.contentOffset = CGPoint(x: 0, y: 2_000)
        #expect(view.guardedRect.minY == 2_000)
        #expect(view.guardedRect.maxY == 2_800)
        let hold = view.hold(CGRect(x: 0, y: 5_000, width: 390, height: 300))
        #expect(view.guardedRect.minY == 2_000)
        #expect(view.guardedRect.maxY == 5_300)
        view.release(hold)
        #expect(view.guardedRect.maxY == 2_800)
    }

    /// An older page lands while the reader is at the oldest row: `session-start` (the first turn's row,
    /// 28 pt) moves into the held page and leaves the index. The reader's next row keeps its place, so
    /// the content moves by that row's shift, not by none (28 pt of drift in a still frame, bench 95622fa8).
    @Test func theReadRowLeavingHandsTheAnchorToTheNextRow() {
        let index = BLayoutIndex()
        index.reset(ids: ["session-start", "a", "b", "c"], gaps: [0, 10, 10, 10], heights: [28, 100, 100, 100])
        let anchors = index.anchors(below: 0, through: 250)
        #expect(anchors.map(\.id) == ["session-start", "a", "b"])
        index.reset(ids: ["a", "b", "c"], gaps: [10, 10, 10], heights: [100, 100, 100])
        let aBefore = anchors[1].top
        #expect(index.shift(keeping: anchors) == (index.top(of: "a") ?? 0) - aBefore)
        #expect(index.shift(keeping: anchors) == -28)
        #expect(index.shift(keeping: []) == nil)
    }

    /// `session-start` moves to the top of each older page that goes in, so it is never the row kept in
    /// place: with it skipped the reader's first message row is, and the page landing above moves the
    /// content by the page's height, the rows on screen staying where they were.
    @Test func aRowThatMovesByDesignIsNeverTheAnchor() {
        let index = BLayoutIndex()
        index.reset(ids: ["session-start", "a", "b"], gaps: [0, 16, 10], heights: [28, 100, 100])
        let anchors = index.anchors(below: 0, through: 250, skipping: ["session-start"])
        #expect(anchors.map(\.id) == ["a", "b"])
        index.reset(ids: ["session-start", "p1", "p2", "a", "b"], gaps: [0, 16, 10, 16, 10], heights: [28, 200, 300, 100, 100])
        #expect(index.shift(keeping: anchors) == 28 + 16 + 200 + 10 + 300 - 28)
        let alone = BLayoutIndex()
        alone.reset(ids: ["session-start"], gaps: [0], heights: [28])
        #expect(alone.anchors(below: 0, through: 250, skipping: ["session-start"]).map(\.id) == ["session-start"])
    }

    /// An offset set with no animation (the first position at the bottom, a jump to the oldest row) leaves
    /// the presentation layer at the old place until the next commit: the drawn region is then what shows,
    /// never the span between the two (every row in it placed and drawn on the spot).
    @Test func theDrawnRegionFollowsThePresentationOnlyWhileBoundsAnimate() {
        let view = BListView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        view.contentSize = CGSize(width: 390, height: 20_000)
        view.contentOffset = CGPoint(x: 0, y: 15_000)
        #expect(!BListView.animatesBounds(view.layer))
        #expect(view.drawnRect == view.visibleRect)
        let move = CABasicAnimation(keyPath: "bounds.origin")
        move.duration = 10
        view.layer.add(move, forKey: "bounds.origin")
        #expect(BListView.animatesBounds(view.layer))
        view.layer.removeAllAnimations()
        #expect(!BListView.animatesBounds(view.layer))
    }
}
#endif
