import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct NativePopupMonogramCacheTests {
    private static func drawView(_ view: NSView) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: max(1, Int(view.bounds.width)), pixelsHigh: max(1, Int(view.bounds.height)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func reusesCachedBorderPathAcrossRedrawsAndRebuildsOnResize() throws {
        let monogram = NativePopupMonogram(text: "C")
        monogram.layout()
        Self.drawView(monogram)
        let first = try #require(monogram.cachedBorderPath)
        Self.drawView(monogram)
        let second = try #require(monogram.cachedBorderPath)
        #expect(first.path === second.path)

        monogram.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        monogram.layout()
        Self.drawView(monogram)
        let resized = try #require(monogram.cachedBorderPath)
        #expect(resized.path !== first.path)
    }
}
