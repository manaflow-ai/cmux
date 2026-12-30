import AppKit
@testable import CmuxNextActions
import Testing

@MainActor @Suite struct ActionMenuIconCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentSymbolsAndClearsOnPointSizeChange() throws {
        _ = NSApplication.shared
        let cache = ActionMenuIconCache(maxEntries: 2)
        let fakeLookup: @MainActor (String, String?, NSImage.SymbolConfiguration) -> NSImage? = { _, _, _ in
            NSImage(size: NSSize(width: 14, height: 14))
        }

        _ = try #require(cache.symbol(named: "a", pointSize: 13, lookup: fakeLookup))
        let iconB = try #require(cache.symbol(named: "b", pointSize: 13, lookup: fakeLookup))
        #expect(cache.count == 2)
        #expect(cache.lookupCount == 2)

        // Inserting a 3rd symbol evicts only "a", retaining "b" with identical NSImage instance.
        _ = try #require(cache.symbol(named: "c", pointSize: 13, lookup: fakeLookup))
        #expect(cache.count == 2)
        #expect(cache.lookupCount == 3)

        let hitB = try #require(cache.symbol(named: "b", pointSize: 13, lookup: fakeLookup))
        #expect(hitB === iconB)
        #expect(cache.lookupCount == 3)

        _ = try #require(cache.symbol(named: "a", pointSize: 13, lookup: fakeLookup))
        #expect(cache.lookupCount == 4)

        // Changing menu font point size clears both entries and eviction order.
        _ = try #require(cache.symbol(named: "a", pointSize: 15, lookup: fakeLookup))
        #expect(cache.count == 1)
        #expect(cache.lookupCount == 5)
    }
}
