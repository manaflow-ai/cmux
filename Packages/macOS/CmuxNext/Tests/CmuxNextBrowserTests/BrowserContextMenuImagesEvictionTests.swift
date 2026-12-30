import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct BrowserContextMenuImagesEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentContextMenuIcons() {
        _ = NSApplication.shared
        let cache = BrowserContextMenuImages(maxEntries: 2)

        _ = cache.image(for: .symbol("globe"))
        let star = cache.image(for: .symbol("star"))
        #expect(cache.count == 2)
        #expect(cache.makeCount == 2)

        // Inserting a 3rd icon evicts only "globe", keeping "star" resident with identical NSImage instance.
        _ = cache.image(for: .symbol("terminal"))
        #expect(cache.count == 2)
        #expect(cache.makeCount == 3)

        let starHit = cache.image(for: .symbol("star"))
        #expect(starHit === star)
        #expect(cache.makeCount == 3)

        _ = cache.image(for: .symbol("globe"))
        #expect(cache.makeCount == 4)
    }
}
