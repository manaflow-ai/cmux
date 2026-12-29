import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarEmojiGlyphViewCacheTests {
    private func render(_ view: NSView) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(view.bounds.width)),
            pixelsHigh: max(1, Int(view.bounds.height)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func cachesEmojiFitAndCTLineAcrossRepeatedDraws() {
        let view = SidebarEmojiGlyphView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        var fitComputes = 0
        var lineBuilds = 0
        view.onFitCompute = { fitComputes += 1 }
        view.onBuildLine = { lineBuilds += 1 }

        view.text = "🚀"
        render(view)
        #expect(fitComputes == 1)
        #expect(lineBuilds == 1)

        // Repeat draw at identical text, bounds, and fill hits both fit and CTLine caches.
        render(view)
        #expect(fitComputes == 1)
        #expect(lineBuilds == 1)

        // Changing fill changes target size and invalidates fit & line caches.
        view.fill = 0.72
        render(view)
        #expect(fitComputes == 2)
        #expect(lineBuilds == 2)

        // Switching emoji text invalidates both caches cleanly.
        view.text = "🔥"
        render(view)
        #expect(fitComputes == 3)
        #expect(lineBuilds == 3)
        render(view)
        #expect(fitComputes == 3)
        #expect(lineBuilds == 3)
    }
}
