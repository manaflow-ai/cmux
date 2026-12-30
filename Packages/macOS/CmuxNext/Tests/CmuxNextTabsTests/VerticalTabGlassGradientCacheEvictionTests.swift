import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct VerticalTabGlassGradientCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentTabGlassAndRimGradients() throws {
        _ = NSApplication.shared
        var cache = VerticalTabGlassGradientCache(maxTabGlassEntries: 2, maxRimEntries: 1)
        let tokens = ThemeScope.app.tokens

        _ = cache.tabGlass(for: .blue, tokens: tokens, alpha: 0.16)
        let second = cache.tabGlass(for: .green, tokens: tokens, alpha: 0.16)
        #expect(cache.tabGlassEntries.count == 2)
        #expect(cache.tabGlassMissCount == 2)

        // Inserting a 3rd tint evicts only the oldest (.blue), retaining .green with identical NSGradient instance.
        _ = cache.tabGlass(for: .purple, tokens: tokens, alpha: 0.16)
        #expect(cache.tabGlassEntries.count == 2)
        #expect(cache.tabGlassMissCount == 3)

        let secondHit = cache.tabGlass(for: .green, tokens: tokens, alpha: 0.16)
        #expect(secondHit.gradient === second.gradient)
        #expect(cache.tabGlassMissCount == 3)

        _ = cache.tabGlass(for: .blue, tokens: tokens, alpha: 0.16)
        #expect(cache.tabGlassMissCount == 4)

        // Bounded FIFO eviction also holds for rim gradients.
        let darkRim = cache.groupRimGradient(isDark: true)
        _ = try #require(darkRim)
        let lightRim = cache.groupRimGradient(isDark: false)
        let light = try #require(lightRim)
        #expect(cache.rimGradientEntries.count == 1)
        #expect(cache.rimMissCount == 2)

        let lightHitRim = cache.groupRimGradient(isDark: false)
        let lightHit = try #require(lightHitRim)
        #expect(lightHit === light)
        #expect(cache.rimMissCount == 2)
    }
}
