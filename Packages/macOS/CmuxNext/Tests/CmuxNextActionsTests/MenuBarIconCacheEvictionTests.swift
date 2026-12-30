import AppKit
@testable import CmuxNextActions
import Foundation
import Testing

@MainActor @Suite struct MenuBarIconCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentAppIconsAndSymbols() throws {
        _ = NSApplication.shared
        var appLoads = 0
        let cache = MenuBarIconCache(
            maxEntries: 2,
            resolveAppURL: { URL(fileURLWithPath: "/Applications/\($0).app") },
            loadIcon: { _ in
                appLoads += 1
                return NSImage(size: NSSize(width: 16, height: 16))
            }
        )

        _ = try #require(cache.appIcon(bundleID: "com.example.a", side: 16))
        let iconB = try #require(cache.appIcon(bundleID: "com.example.b", side: 16))
        #expect(cache.appIconCount == 2)
        #expect(appLoads == 2)

        // Inserting a 3rd app evicts only "com.example.a", keeping "com.example.b" resident.
        _ = try #require(cache.appIcon(bundleID: "com.example.c", side: 16))
        #expect(cache.appIconCount == 2)
        #expect(appLoads == 3)

        let hitB = try #require(cache.appIcon(bundleID: "com.example.b", side: 16))
        #expect(hitB === iconB)
        #expect(appLoads == 3)

        _ = try #require(cache.appIcon(bundleID: "com.example.a", side: 16))
        #expect(appLoads == 4)

        // Same bounded FIFO eviction applies to SF Symbols.
        _ = try #require(cache.symbol(name: "terminal", label: "Terminal", pointSize: 13))
        let globe = try #require(cache.symbol(name: "globe", label: "Globe", pointSize: 13))
        #expect(cache.symbolCount == 2)
        #expect(cache.symbolLookupCount == 2)

        _ = try #require(cache.symbol(name: "star", label: "Star", pointSize: 13))
        #expect(cache.symbolCount == 2)
        #expect(cache.symbolLookupCount == 3)

        let globeHit = try #require(cache.symbol(name: "globe", label: "Globe", pointSize: 13))
        #expect(globeHit === globe)
        #expect(cache.symbolLookupCount == 3)

        _ = try #require(cache.symbol(name: "terminal", label: "Terminal", pointSize: 13))
        #expect(cache.symbolLookupCount == 4)
    }
}
