import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct TabSymbolCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentSymbolsInsteadOfWipingAllEntries() throws {
        _ = NSApplication.shared
        let cache = TabSymbolCache(maxEntries: 2)
        let red = NSColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1)
        let green = NSColor(srgbRed: 0.1, green: 0.8, blue: 0.2, alpha: 1)
        let blue = NSColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1)

        // Fill image cache to capacity (2 entries) and verify hit.
        _ = try #require(cache.image(named: "terminal", tint: red, pointSize: 12, size: 16, scale: 2))
        _ = try #require(cache.image(named: "terminal", tint: green, pointSize: 12, size: 16, scale: 2))
        #expect(cache.imageCount == 2)
        #expect(cache.imageMissCount == 2)

        _ = cache.image(named: "terminal", tint: green, pointSize: 12, size: 16, scale: 2)
        #expect(cache.imageMissCount == 2)

        // Inserting a 3rd entry evicts only the oldest (red), keeping green resident.
        _ = try #require(cache.image(named: "terminal", tint: blue, pointSize: 12, size: 16, scale: 2))
        #expect(cache.imageCount == 2)
        #expect(cache.imageMissCount == 3)

        _ = cache.image(named: "terminal", tint: green, pointSize: 12, size: 16, scale: 2)
        #expect(cache.imageMissCount == 3)

        _ = cache.image(named: "terminal", tint: red, pointSize: 12, size: 16, scale: 2)
        #expect(cache.imageMissCount == 4)

        // Same bounded FIFO eviction holds for layerContents cache.
        _ = try #require(cache.layerContents(named: "terminal", tint: red, pointSize: 12, weight: .regular, scale: 2))
        _ = try #require(cache.layerContents(named: "terminal", tint: green, pointSize: 12, weight: .regular, scale: 2))
        _ = try #require(cache.layerContents(named: "terminal", tint: blue, pointSize: 12, weight: .regular, scale: 2))
        #expect(cache.layerCount == 2)
        #expect(cache.layerMissCount == 3)
        _ = cache.layerContents(named: "terminal", tint: green, pointSize: 12, weight: .regular, scale: 2)
        #expect(cache.layerMissCount == 3)
    }
}
