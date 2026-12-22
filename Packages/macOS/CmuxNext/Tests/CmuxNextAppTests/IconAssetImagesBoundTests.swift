import AppKit
@testable import CmuxNextApp
import CmuxNextSidebar
import CmuxNextTabs
import Foundation
import Observation
import Testing

@MainActor @Suite
struct IconAssetImagesBoundTests {
    private static func assetRef(_ hexChar: Character) -> String {
        "svg:sha256-" + String(repeating: hexChar, count: 64)
    }

    private static func makeFavicon() throws -> SidebarFavicon {
        let svg = Data(##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16" fill="#22d"/></svg>"##.utf8)
        return SidebarFavicon(try #require(IconAssetImages.decode(svg, mediaType: "image/svg+xml")))
    }

    @Test func imagesTabImagesAndRequestedAreBoundedByLRU() throws {
        let cache = IconAssetImages(capacity: 3)
        let a = Self.assetRef("a"), b = Self.assetRef("b"), c = Self.assetRef("c"), d = Self.assetRef("d")
        let fa = try Self.makeFavicon(), fb = try Self.makeFavicon(), fc = try Self.makeFavicon(), fd = try Self.makeFavicon()

        cache.requested.set(true, for: a)
        #expect(cache.requested.peek(a) != nil)
        cache.store(fa, for: a)
        #expect(cache.requested.peek(a) == nil, "storing a decoded asset clears it from requested so eviction can refetch")
        cache.store(fb, for: b)
        cache.store(fc, for: c)
        #expect(cache.images.count == 3)

        // Touch `a` so `b` becomes least recently used.
        #expect(cache.image(a, owner: nil)?.image === fa.image)
        cache.store(fd, for: d)
        #expect(cache.images.count == 3)
        #expect(cache.image(b, owner: nil) == nil, "LRU entry `b` was evicted")
        #expect(cache.image(a, owner: nil)?.image === fa.image)
        #expect(cache.image(c, owner: nil)?.image === fc.image)
        #expect(cache.image(d, owner: nil)?.image === fd.image)

        // tabImages is bounded by LRU and preserves wrapper identity on hit.
        let ta = try #require(cache.tabImage(for: a, owner: nil))
        _ = try #require(cache.tabImage(for: c, owner: nil))
        _ = try #require(cache.tabImage(for: d, owner: nil))
        #expect(cache.tabImage(for: a, owner: nil) === ta)
        cache.store(fb, for: b)
        _ = try #require(cache.tabImage(for: b, owner: nil))
        #expect(cache.tabImages.count == 3)
        #expect(cache.tabImage(for: a, owner: nil) === ta, "touched `a` stays cached in tabImages")

        // requested is bounded by LRU too so negative/in-flight entries never grow unboundedly.
        cache.requested.set(true, for: a)
        cache.requested.set(true, for: b)
        cache.requested.set(true, for: c)
        cache.requested.set(true, for: d)
        #expect(cache.requested.count == 3)
        #expect(cache.requested.peek(a) == nil)
        #expect(cache.requested.peek(b) != nil && cache.requested.peek(c) != nil && cache.requested.peek(d) != nil)
    }

    @Test func observersRedrawOnStoreWithoutMutatingObservedStateOnCacheHit() throws {
        let cache = IconAssetImages(capacity: 4)
        let a = Self.assetRef("1")
        let fa = try Self.makeFavicon()
        var changed = false
        withObservationTracking {
            #expect(cache.image(a, owner: nil) == nil)
        } onChange: {
            changed = true
        }
        cache.store(fa, for: a)
        #expect(changed, "storing a decoded asset notifies observers")

        var hitChanged = false
        withObservationTracking {
            #expect(cache.image(a, owner: nil)?.image === fa.image)
        } onChange: {
            hitChanged = true
        }
        #expect(cache.image(a, owner: nil)?.image === fa.image)
        #expect(!hitChanged, "LRU cache hits must not trigger @Observable mutations")
    }
}
