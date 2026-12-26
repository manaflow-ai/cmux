import AppKit
@testable import CmuxNextApp
import CmuxNextSidebar
import CmuxNextTabs
import Foundation
import Observation
import os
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

    @Test func imagesTabImagesAndFailedAreBoundedByLRU() throws {
        let cache = IconAssetImages(capacity: 3)
        let a = Self.assetRef("a"), b = Self.assetRef("b"), c = Self.assetRef("c"), d = Self.assetRef("d")
        let fa = try Self.makeFavicon(), fb = try Self.makeFavicon(), fc = try Self.makeFavicon(), fd = try Self.makeFavicon()

        cache.failed.set(true, for: a)
        #expect(cache.failed.peek(a) != nil)
        cache.store(fa, for: a)
        #expect(cache.failed.peek(a) == nil, "storing a decoded asset clears any prior failure marker")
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

        // failed is bounded by LRU too so refused/corrupt asset ids never grow unboundedly.
        cache.failed.set(true, for: a)
        cache.failed.set(true, for: b)
        cache.failed.set(true, for: c)
        cache.failed.set(true, for: d)
        #expect(cache.failed.count == 3)
        #expect(cache.failed.peek(a) == nil)
        #expect(cache.failed.peek(b) != nil && cache.failed.peek(c) != nil && cache.failed.peek(d) != nil)
    }

    @Test func observersRedrawOnlyForTheirOwnIconWithoutReloadStorms() throws {
        let cache = IconAssetImages(capacity: 2)
        let a = Self.assetRef("1"), b = Self.assetRef("2"), c = Self.assetRef("3")
        let fa = try Self.makeFavicon(), fb = try Self.makeFavicon(), fc = try Self.makeFavicon()

        let aChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            #expect(cache.image(a, owner: nil) == nil)
        } onChange: {
            aChanged.withLock { $0 = true }
        }
        // Storing an unrelated icon `b` does not wake an observer of `a`.
        cache.store(fb, for: b)
        #expect(!aChanged.withLock { $0 }, "unrelated icon stores must not invalidate observers of `a`")

        // Storing `a` itself notifies `a`'s observer.
        cache.store(fa, for: a)
        #expect(aChanged.withLock { $0 }, "storing `a` notifies observers of `a`")

        // Cache hits and evicting `a` by storing `c` must not spuriously re-trigger `a`'s observer.
        let hitOrEvictChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            #expect(cache.image(a, owner: nil)?.image === fa.image)
        } onChange: {
            hitOrEvictChanged.withLock { $0 = true }
        }
        #expect(cache.image(a, owner: nil)?.image === fa.image)
        cache.store(fc, for: c)
        #expect(!hitOrEvictChanged.withLock { $0 }, "cache hits and unrelated evictions must not cause reload loops")
    }
}
