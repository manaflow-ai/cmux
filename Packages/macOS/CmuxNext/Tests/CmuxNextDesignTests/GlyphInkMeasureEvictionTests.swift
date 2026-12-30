import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GlyphInkMeasureEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentMeasuredImagesWithoutWipingAll() {
        _ = NSApplication.shared
        let measure = GlyphInkMeasure(maxEntries: 2)
        let imgA = NSImage(size: NSSize(width: 16, height: 16))
        let imgB = NSImage(size: NSSize(width: 18, height: 18))
        let imgC = NSImage(size: NSSize(width: 20, height: 20))

        _ = measure.glyph(of: imgA)
        _ = measure.glyph(of: imgB)
        #expect(measure.cachedCount == 2)
        #expect(measure.measureCount == 2)

        // Hit on imgB skips bitmap pixel scan.
        _ = measure.glyph(of: imgB)
        #expect(measure.measureCount == 2)

        // Inserting imgC evicts only imgA, keeping imgB resident.
        _ = measure.glyph(of: imgC)
        #expect(measure.cachedCount == 2)
        #expect(measure.measureCount == 3)

        _ = measure.glyph(of: imgB)
        #expect(measure.measureCount == 3)

        _ = measure.glyph(of: imgA)
        #expect(measure.measureCount == 4)
    }
}
