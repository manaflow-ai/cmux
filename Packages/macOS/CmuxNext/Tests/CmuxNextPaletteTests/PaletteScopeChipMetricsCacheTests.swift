import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor @Suite("PaletteKeywordHintView label metrics cache")
struct PaletteScopeChipMetricsCacheTests {
    @Test("reuses cached label metrics across fittingWidth and layout and invalidates on title change")
    func cachesKeywordHintLabelMetrics() throws {
        let hint = PaletteKeywordHintView(frame: NSRect(x: 0, y: 0, width: 180, height: 28))
        hint.update(title: "Tabs")
        let width1 = hint.fittingWidth
        let first = try #require(hint.cachedLabelMetrics)

        hint.layoutSubtreeIfNeeded()
        #expect(hint.cachedLabelMetrics?.key == first.key)
        #expect(hint.fittingWidth == width1)

        hint.update(title: "Tabs")
        #expect(hint.cachedLabelMetrics?.key == first.key)

        hint.update(title: "Bookmarks")
        _ = hint.fittingWidth
        let updated = try #require(hint.cachedLabelMetrics)
        #expect(updated.key != first.key)
    }
}
