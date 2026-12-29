import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct InkCenteredGlyphViewCacheTests {
    private static func makeGlyph(width: CGFloat = 16, height: CGFloat = 16, description: String = "Test") -> NSImage {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.black.setFill()
            rect.insetBy(dx: 3, dy: 3).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    @Test func cachesCenteredGlyphAcrossTogglesAndSkipsUnchangedBackingProperties() {
        let reloadGlyph = Self.makeGlyph(description: "Reload")
        let stopGlyph = Self.makeGlyph(description: "Stop")

        let view = InkCenteredGlyphView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        view.glyph = reloadGlyph
        let firstImage = view.image
        #expect(firstImage != nil)
        #expect(view.viewRenderCount == 1)
        #expect(view.centeredRenderCount == 1)

        // Non-scale backing property callback hits view cache without re-rasterizing.
        view.viewDidChangeBackingProperties()
        #expect(view.viewRenderCount == 1)
        #expect(view.centeredRenderCount == 1)

        // Switching to a second glyph renders it once, then toggling back hits the per-instance cache.
        view.glyph = stopGlyph
        #expect(view.centeredRenderCount == 2)
        view.glyph = reloadGlyph
        #expect(view.image === firstImage)
        #expect(view.centeredRenderCount == 2)

        // Changing size invalidates the cached bitmap for that size.
        view.setFrameSize(NSSize(width: 32, height: 32))
        #expect(view.centeredRenderCount == 3)
    }
}
