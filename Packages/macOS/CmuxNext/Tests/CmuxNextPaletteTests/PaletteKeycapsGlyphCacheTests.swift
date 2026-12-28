import AppKit
import Testing
@testable import CmuxNextPalette

@MainActor
@Suite struct PaletteKeycapsGlyphCacheTests {
    @Test func glyphMetricsCacheReusesAcrossRedrawsAndInvalidatesOnFontChange() {
        let view = PaletteKeycapsView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        var calls = 0
        view.measureGlyphMetrics = { text, font in
            calls += 1
            return PaletteKeycapsView.defaultGlyphMetrics(text, font: font)
        }
        let regular = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        let larger = NSFont.systemFont(ofSize: 16, weight: .medium)

        let first = view.cachedGlyphMetrics(for: "⌘", font: regular)
        let second = view.cachedGlyphMetrics(for: "⌘", font: regular)
        #expect(first == second)
        #expect(first.centersOwnInk)
        #expect(calls == 1)

        let letter = view.cachedGlyphMetrics(for: "K", font: regular)
        #expect(!letter.centersOwnInk)
        #expect(calls == 2)

        _ = view.cachedGlyphMetrics(for: "⌘", font: larger)
        #expect(calls == 3)
    }
}
