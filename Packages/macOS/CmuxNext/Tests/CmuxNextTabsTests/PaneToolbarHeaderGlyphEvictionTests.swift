import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct PaneToolbarHeaderGlyphEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentGlyphsInsteadOfWipingCache() throws {
        _ = NSApplication.shared
        let cache = PaneToolbarHeaderGlyph.ButtonGlyphCache(maxEntries: 2)
        let make: (String, CGFloat) -> NSImage? = { _, box in NSImage(size: NSSize(width: box, height: box)) }

        _ = try #require(cache.resolve(name: "terminal", box: 16, make: make))
        let globe = try #require(cache.resolve(name: "globe", box: 16, make: make))
        #expect(cache.count == 2)
        #expect(cache.missCount == 2)

        // Inserting a 3rd glyph evicts only "terminal", keeping "globe" resident.
        _ = try #require(cache.resolve(name: "star", box: 16, make: make))
        #expect(cache.count == 2)
        #expect(cache.missCount == 3)

        let globeHit = try #require(cache.resolve(name: "globe", box: 16, make: make))
        #expect(globeHit === globe)
        #expect(cache.missCount == 3)

        _ = try #require(cache.resolve(name: "terminal", box: 16, make: make))
        #expect(cache.missCount == 4)
    }
}
