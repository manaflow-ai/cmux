import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GlassMenuListFastPathTests {
    @Test func glassMenuListCachesRowHeightsLayoutKeyAndHighlightsInO1() throws {
        let list = GlassMenuListView(frame: .zero)
        let first = NSMenuItem(title: "New Tab", action: nil, keyEquivalent: "t")
        let second = NSMenuItem(title: "Close Tab", action: nil, keyEquivalent: "w")
        list.load([
            GlassMenuRow(item: first),
            GlassMenuRow(item: nil),
            GlassMenuRow(item: second),
        ])

        let fitted = list.fittingMenuSize()
        let cachedHeights = try #require(list.cachedRowHeights)
        #expect(cachedHeights.heights.count == 3)
        #expect(fitted.width >= GlassMenuListView.minWidth)

        list.frame = NSRect(origin: .zero, size: fitted)
        list.layout()
        let key1 = try #require(list.cachedLayoutKey)
        #expect(list.cachedRowHeights?.key == cachedHeights.key)

        // Repeat layout with unchanged bounds reuses cachedLayoutKey and cachedRowHeights.
        list.layout()
        #expect(list.cachedLayoutKey == key1)
        #expect(list.cachedRowHeights?.key == cachedHeights.key)

        // O(1) highlight transitions toggle only the previous and newly selected rows.
        list.highlight(0)
        #expect((list.view(at: 0) as? PopupRowView)?.isHighlighted == true)
        #expect((list.view(at: 2) as? PopupRowView)?.isHighlighted == false)

        list.highlight(2)
        #expect((list.view(at: 0) as? PopupRowView)?.isHighlighted == false)
        #expect((list.view(at: 2) as? PopupRowView)?.isHighlighted == true)

        list.highlight(nil)
        #expect((list.view(at: 2) as? PopupRowView)?.isHighlighted == false)
    }
}
