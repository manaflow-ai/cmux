import AppKit
@testable import CmuxNextOnboarding
import Testing

@MainActor @Suite struct SplashOpeningGlyphsCacheTests {
    @Test func glyphsViewBuildsCTLinesOnceAcrossRepeatedDraws() throws {
        let metrics = SplashOpeningTextMetrics(terminalHeight: 360)
        let view = SplashOpeningGlyphsView(glyphs: SplashIntroLeadIn.prompt, lineY: metrics.firstLineY, metrics: metrics)
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: max(1, Int(ceil(view.bounds.width))), pixelsHigh: max(1, Int(ceil(view.bounds.height))),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        view.draw(view.bounds)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        #expect(view.lineBuildCount == 1)
    }
}
