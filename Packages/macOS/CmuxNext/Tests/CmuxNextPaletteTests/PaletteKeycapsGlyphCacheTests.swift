import AppKit
import Testing
@testable import CmuxNextPalette

@MainActor
@Suite struct PaletteKeycapsGlyphCacheTests {
    @Test func glyphMetricsCachePopulatesReusesAndSeparatesByFont() {
        let view = PaletteKeycapsView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let regular = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        let larger = NSFont.systemFont(ofSize: 16, weight: .medium)

        #expect(view.glyphMetricsCache.isEmpty)
        let first = view.cachedGlyphMetrics(for: "⌘", font: regular)
        let second = view.cachedGlyphMetrics(for: "⌘", font: regular)
        #expect(first == second)
        #expect(first == PaletteKeycapsView.defaultGlyphMetrics("⌘", font: regular))
        #expect(first.centersOwnInk)
        #expect(view.glyphMetricsCache.count == 1)

        let letter = view.cachedGlyphMetrics(for: "K", font: regular)
        #expect(!letter.centersOwnInk)
        #expect(view.glyphMetricsCache.count == 2)

        let enlarged = view.cachedGlyphMetrics(for: "⌘", font: larger)
        #expect(enlarged == PaletteKeycapsView.defaultGlyphMetrics("⌘", font: larger))
        #expect(view.glyphMetricsCache.count == 3)
    }
}
