import AppKit
@testable import CmuxNextOnboarding
import Testing

@MainActor @Suite struct SplashOpeningWakeFastPathTests {
    @Test func splashOpeningGlyphsViewPrecomputesCTLinesOnce() throws {
        let metrics = SplashOpeningTextMetrics(terminalHeight: 360)
        let glyphs = SplashIntroLeadIn.glyphs(SplashIntroLeadIn.prompt, from: 0, rgb: SplashIntroLeadIn.promptRGB)
        let view = SplashOpeningGlyphsView(glyphs: glyphs, lineY: SplashOpeningTextMetrics.promptY, metrics: metrics)
        #expect(view.preparedGlyphs.count == glyphs.count)
        let firstLine = try #require(view.preparedGlyphs.first?.line)
        #expect(firstLine === view.preparedGlyphs.first?.line)
    }

    @Test func splashOpeningWakeViewCachesBuiltMetricsForSameHeight() throws {
        let wake = SplashOpeningWakeView(frame: NSRect(x: 0, y: 0, width: 520, height: 360))
        wake.start(at: 1.0)
        let metrics1 = try #require(wake.builtMetrics)
        #expect(metrics1.height == 360)
        wake.start(at: 2.0)
        let metrics2 = try #require(wake.builtMetrics)
        #expect(metrics2.height == metrics1.height)
        #expect(metrics2.fontSize == metrics1.fontSize)
        wake.stop()
        #expect(wake.isHidden)
    }
}
