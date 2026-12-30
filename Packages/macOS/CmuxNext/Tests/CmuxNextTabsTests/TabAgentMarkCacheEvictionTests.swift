import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct TabAgentMarkCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentAgentMarks() throws {
        _ = NSApplication.shared
        let cache = TabAgentMarkCache(maxEntries: 2)
        let red = NSColor(srgbRed: 0.9, green: 0.2, blue: 0.2, alpha: 1)
        let green = NSColor(srgbRed: 0.2, green: 0.8, blue: 0.3, alpha: 1)
        let blue = NSColor(srgbRed: 0.2, green: 0.3, blue: 0.9, alpha: 1)

        _ = try #require(cache.image(brand: "claude", tint: red, size: 14, scale: 2))
        let greenMark = try #require(cache.image(brand: "claude", tint: green, size: 14, scale: 2))
        #expect(cache.count == 2)
        #expect(cache.renderCount == 2)

        // Inserting a 3rd entry evicts only the oldest (red), keeping green resident.
        _ = try #require(cache.image(brand: "claude", tint: blue, size: 14, scale: 2))
        #expect(cache.count == 2)
        #expect(cache.renderCount == 3)

        let greenHit = try #require(cache.image(brand: "claude", tint: green, size: 14, scale: 2))
        #expect(greenHit === greenMark)
        #expect(cache.renderCount == 3)

        _ = try #require(cache.image(brand: "claude", tint: red, size: 14, scale: 2))
        #expect(cache.renderCount == 4)
    }
}
