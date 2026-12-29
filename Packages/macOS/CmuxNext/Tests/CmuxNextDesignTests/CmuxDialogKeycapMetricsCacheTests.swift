import AppKit
@testable import CmuxNextDesign
import Testing

/// Verifies that ``CmuxDialogKeycapView`` shares its cached glyph size across sizing queries and layout passes.
@MainActor @Suite struct CmuxDialogKeycapMetricsCacheTests {
    @Test func sharesCachedNaturalSizeAcrossSizingAndLayout() throws {
        let keycap = CmuxDialogKeycapView("esc", style: .linearKbd)
        #expect(keycap.cachedNaturalSize == nil)

        let width = keycap.width(forHeight: 20)
        let first = try #require(keycap.cachedNaturalSize)
        #expect(width >= 20)
        #expect(first.key.text == "esc")
        #expect(first.size.width > 0)
        #expect(first.size.height > 0)

        keycap.frame = NSRect(x: 0, y: 0, width: width, height: 20)
        keycap.layoutSubtreeIfNeeded()
        #expect(keycap.cachedNaturalSize?.key == first.key)
        #expect(keycap.cachedNaturalSize?.size == first.size)
        #expect(keycap.label.frame.size == first.size)
    }
}
