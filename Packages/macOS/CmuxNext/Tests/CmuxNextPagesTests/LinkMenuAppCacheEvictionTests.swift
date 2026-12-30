import AppKit
import CmuxNextCompat
@testable import CmuxNextPages
import Foundation
import Testing

@Suite struct LinkMenuAppCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentAppLookups() {
        let now = ContinuousClock.now
        let cache = LinkMenuAppCache(ttl: .seconds(60), maxEntries: 2, now: { now })
        let calls = Mutex(0)
        let compute: @Sendable () -> [URL] = {
            calls.withLock { $0 += 1 }
            return [URL(fileURLWithPath: "/Applications/Safari.app")]
        }

        _ = cache.apps(for: "https", compute: compute)
        _ = cache.apps(for: "mailto", compute: compute)
        #expect(cache.entryCount == 2)
        #expect(calls.withLock { $0 } == 2)

        // Inserting a 3rd key evicts only the oldest ("https"), keeping "mailto" resident.
        _ = cache.apps(for: "ssh", compute: compute)
        #expect(cache.entryCount == 2)
        #expect(calls.withLock { $0 } == 3)

        _ = cache.apps(for: "mailto", compute: compute)
        #expect(calls.withLock { $0 } == 3)

        _ = cache.apps(for: "https", compute: compute)
        #expect(calls.withLock { $0 } == 4)
    }

    @MainActor @Test func boundedFIFOEvictionRetainsRecentIcons() throws {
        _ = NSApplication.shared
        let store = LinkMenuAppCache.IconStore(maxIcons: 2)
        let make: () -> NSImage? = { NSImage(size: NSSize(width: 16, height: 16)) }

        _ = try #require(store.resolve(key: "a", make: make))
        let iconB = try #require(store.resolve(key: "b", make: make))
        #expect(store.count == 2)
        #expect(store.missCount == 2)

        _ = try #require(store.resolve(key: "c", make: make))
        #expect(store.count == 2)
        #expect(store.missCount == 3)

        // "b" remains resident with identical NSImage instance; "a" was evicted.
        let hitB = try #require(store.resolve(key: "b", make: make))
        #expect(hitB === iconB)
        #expect(store.missCount == 3)

        _ = try #require(store.resolve(key: "a", make: make))
        #expect(store.missCount == 4)
    }
}
