import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import QuartzCore
import Testing

/// A colored tab draws its glass tint (Lawrence 2026-12-05 picked it from the color styles in #75022): a wash of its
/// color over its pill, lit at its visual top, a step stronger when selected; an uncolored tab draws none. The prototype
/// measured the fade upside down in the cell's flipped tree, so the direction is held here.
@MainActor @Suite(.serialized) struct TabGlassTintTests {
    private func cell(tint: GroupColor?, icon: TabIcon = .none, pinned: Bool = false) -> TabCell {
        var item = TabItem(id: TabID("t"), title: "Deploy staging", icon: icon)
        (item.tint, item.isPinned) = (tint, pinned)
        let cell = TabCell(item: item)
        cell.frame = CGRect(x: 0, y: 0, width: 200, height: 32)
        cell.layoutLayers()
        return cell
    }

    private func alpha(_ cell: TabCell, _ stop: Int) throws -> CGFloat {
        let colors = try #require(cell.glassLayer?.colors as? [CGColor])
        return colors[stop].alpha
    }

    @Test func aColoredTabDrawsItsGlassOverItsPillLitAtTheTop() throws {
        let cell = cell(tint: .blue)
        let glass = try #require(cell.glassLayer, "a colored tab draws its glass tint")
        #expect(glass.superlayer === cell.layer)
        let layers = try #require(cell.layer.sublayers)
        let index = try #require(layers.firstIndex(of: glass)), background = try #require(layers.firstIndex(of: cell.backgroundLayer))
        #expect(index == background + 1, "the tint lies on the pill's fill, under the icon and title")
        #expect(glass.frame.width > 0 && glass.frame.height > 0, "the tint covers the pill")
        #expect(glass.cornerRadius == cell.backgroundLayer.cornerRadius, "and takes its corners")
        #expect(glass.startPoint.y == 1 && glass.endPoint.y == 0, "the cell's tree is flipped: unit y 1 is its visual top")
        #expect(try alpha(cell, 0) > alpha(cell, 2), "stronger at the lit top than at the bottom")
        let rest = try alpha(cell, 1)
        cell.isSelected = true
        #expect(try alpha(cell, 1) > rest, "selection steps the tint up")
    }

    @Test func anUncoloredTabDrawsNoneAndClearingTheColorDropsIt() throws {
        #expect(cell(tint: nil).glassLayer == nil)
        let colored = cell(tint: .green)
        #expect(colored.glassLayer != nil)
        var item = colored.item
        item.tint = nil
        colored.update(item: item)
        colored.layoutLayers()
        #expect(colored.glassLayer == nil, "Reset Tab Color takes the tint away")
    }

    /// A colored pinned tab with no icon of its own shows its pin (the old dot gave way to the glass tint).
    @Test func aColoredPinnedTabWithNoIconShowsItsPin() {
        #expect(cell(tint: .red, pinned: true).iconLayer.contents != nil)
        #expect(cell(tint: .red).iconLayer.contents == nil, "an unpinned colored tab with no icon draws no dot: the tint says it")
    }
}
