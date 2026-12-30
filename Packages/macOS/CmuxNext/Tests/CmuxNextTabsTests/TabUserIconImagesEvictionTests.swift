import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct TabUserIconImagesEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentSymbolsAndEmojis() throws {
        _ = NSApplication.shared
        let images = TabUserIconImages(limit: 2)

        #expect(images.draws(symbol: "terminal"))
        #expect(images.draws(symbol: "globe"))
        #expect(images.symbolLookupCount == 2)
        #expect(images.symbolCacheCount == 2)

        // Repeated lookup hits cache.
        #expect(images.draws(symbol: "globe"))
        #expect(images.symbolLookupCount == 2)

        // Inserting a 3rd symbol evicts only the oldest ("terminal"), keeping "globe" cached.
        #expect(images.draws(symbol: "star"))
        #expect(images.symbolCacheCount == 2)
        #expect(images.symbolLookupCount == 3)

        #expect(images.draws(symbol: "globe"))
        #expect(images.symbolLookupCount == 3)
        #expect(images.draws(symbol: "terminal"))
        #expect(images.symbolLookupCount == 4)

        // Same bounded FIFO eviction applies to rendered emoji images.
        _ = try #require(images.emoji("🚀"))
        _ = try #require(images.emoji("🔥"))
        #expect(images.emojiDrawCount == 2)
        #expect(images.emojiCacheCount == 2)

        _ = try #require(images.emoji("✨"))
        #expect(images.emojiDrawCount == 3)
        #expect(images.emojiCacheCount == 2)

        _ = try #require(images.emoji("🔥"))
        #expect(images.emojiDrawCount == 3)
        _ = try #require(images.emoji("🚀"))
        #expect(images.emojiDrawCount == 4)
    }
}
