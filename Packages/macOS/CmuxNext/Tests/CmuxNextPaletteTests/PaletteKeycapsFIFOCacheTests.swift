import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite struct PaletteKeycapsFIFOCacheTests {
    @Test func glyphMetricsCacheUsesBoundedFIFOEviction() {
        _ = NSApplication.shared
        let view = PaletteKeycapsView(frame: .zero)
        let font = NSFont.systemFont(ofSize: 12)
        let limit = PaletteKeycapsView.glyphMetricsCacheLimit

        for i in 0..<(limit + 5) {
            _ = view.cachedGlyphMetrics(for: "K\(i)", font: font)
        }
        #expect(view.glyphMetricsCache.count == limit)
        #expect(view.glyphMetricsCache[PaletteKeycapsView.GlyphMetricsKey(text: "K0", font: font)] == nil)
        #expect(view.glyphMetricsCache[PaletteKeycapsView.GlyphMetricsKey(text: "K\(limit + 4)", font: font)] != nil)
    }
}
