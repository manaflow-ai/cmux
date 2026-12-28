import AppKit
@testable import CmuxNextActions
import Testing

@MainActor
struct ActionMenuIconCacheTests {
    @Test func menuIconCacheReusesConfiguredSymbolInvalidatesOnFontSizeChangeAndSkipsNil() throws {
        let cache = ActionMenuIconCache()
        var calls = 0
        var available = false

        let lookup: @MainActor (String, String?, NSImage.SymbolConfiguration) -> NSImage? = { name, label, config in
            calls += 1
            guard available else { return nil }
            return NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(config)
        }

        // Unresolved misses are not permanently cached.
        #expect(cache.symbol(named: "link", pointSize: 13, lookup: lookup) == nil)
        #expect(calls == 1)

        available = true
        let first = try #require(cache.symbol(named: "link", pointSize: 13, lookup: lookup))
        #expect(first.isTemplate)
        #expect(calls == 2)

        // Repeat lookup at same point size hits cache with 0 lookups.
        let second = try #require(cache.symbol(named: "link", pointSize: 13, lookup: lookup))
        #expect(first === second)
        #expect(calls == 2)

        // Menu font point-size change invalidates cached icons cleanly.
        let larger = try #require(cache.symbol(named: "link", pointSize: 15, lookup: lookup))
        #expect(larger !== first)
        #expect(calls == 3)
    }

    @Test func actionRegistryRowIconReusesCachedTemplateImage() throws {
        let registry = ActionRegistry(catalog: [])
        #expect(registry.rowIcon("command") == nil)
        let first = try #require(registry.rowIcon("link"))
        let second = try #require(registry.rowIcon("link"))
        #expect(first === second)
        #expect(first.isTemplate)
    }
}
