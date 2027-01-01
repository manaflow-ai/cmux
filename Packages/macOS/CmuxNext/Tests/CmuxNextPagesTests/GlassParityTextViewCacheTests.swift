import AppKit
@testable import CmuxNextPages
import Testing

@MainActor @Suite struct GlassParityTextViewCacheTests {
    @Test func textViewReusesCTLinesWithinAppearanceAndInvalidatesOnAppearanceChange() throws {
        let view = GlassParityTextView(frame: NSRect(x: 0, y: 0, width: 220, height: 60), title: "Glass", detail: "Detail")
        view.appearance = NSAppearance(named: .darkAqua)
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 220, pixelsHigh: 60,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        view.draw(view.bounds)
        let firstLine = try #require(view.cachedLines?.items.first?.line)
        view.draw(view.bounds)
        let secondLine = try #require(view.cachedLines?.items.first?.line)
        #expect(firstLine === secondLine)
        view.appearance = NSAppearance(named: .aqua)
        view.draw(view.bounds)
        let lightLine = try #require(view.cachedLines?.items.first?.line)
        #expect(lightLine !== firstLine)
        NSGraphicsContext.restoreGraphicsState()
    }
}
