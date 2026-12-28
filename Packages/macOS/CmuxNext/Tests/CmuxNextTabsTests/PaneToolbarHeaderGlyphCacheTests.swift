import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor
struct PaneToolbarHeaderGlyphCacheTests {
    @Test func styledButtonCachesPackAndSystemGlyphsPerBox() throws {
        let button = TitlebarBandButton(symbol: "globe")
        var fallbackCalls = 0
        PaneToolbarHeaderGlyph.style(button) { _, _ in
            fallbackCalls += 1
            return nil
        }

        let custom = try #require(button.customImage)
        let globe1 = try #require(custom("globe", 16))
        let globe2 = try #require(custom("globe", 16))
        #expect(globe1 === globe2)
        #expect(globe1.isTemplate)

        let globeLarge = try #require(custom("globe", 20))
        #expect(globeLarge !== globe1)

        let gear1 = try #require(custom("gearshape", 16))
        let gear2 = try #require(custom("gearshape", 16))
        #expect(gear1 === gear2)
        #expect(fallbackCalls == 0)
    }
}
