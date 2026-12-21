@testable import CmuxMetalList
import CmuxMetalListCore
import CoreGraphics
import Testing

@Suite struct ListCacheTests {
    @Test func evictsTheLeastRecentlyUsedOverTheByteCap() {
        let cache = ListLRUCache<String, Int>(limits: .init(bytes: 100, count: 100))
        var evicted: [String] = []
        cache.onEvict = { key, _ in evicted.append(key) }
        for index in 0..<10 { cache.insert(index, for: "k\(index)", cost: 10) }
        #expect(cache.totalCost == 100 && evicted.isEmpty)
        _ = cache.value(for: "k0") // k0 is now the most recently used
        cache.insert(10, for: "k10", cost: 10)
        // Over the cap: down to 90 bytes, oldest first, never k0.
        #expect(cache.totalCost <= 90)
        #expect(evicted.first == "k1")
        #expect(cache.contains("k0") && cache.contains("k10"))
        #expect(cache.evictions == evicted.count)
    }

    @Test func evictsOverTheCountCapAndKeepsWhatThisPassUsed() {
        let cache = ListLRUCache<Int, Int>(limits: .init(bytes: .max, count: 10))
        for index in 0..<10 { cache.insert(index, for: index, cost: 1) }
        cache.beginPass()
        for index in 0..<10 { _ = cache.value(for: index) }
        // Everything is in use by this pass: nothing can go, even over the cap.
        cache.insert(10, for: 10, cost: 1)
        #expect(cache.count == 11)
        cache.beginPass()
        _ = cache.value(for: 3)
        cache.trim()
        #expect(cache.count <= 9)
        #expect(cache.contains(3))
        // Lowering the limits trims at once.
        cache.limits = .init(bytes: .max, count: 2)
        #expect(cache.count <= 2)
    }

    @Test func replacingAndRemovingKeepTheTotalRight() {
        let cache = ListLRUCache<String, Int>(limits: .init(bytes: 1_000, count: 10))
        cache.insert(1, for: "a", cost: 300)
        cache.insert(2, for: "a", cost: 100)
        #expect(cache.totalCost == 100 && cache.count == 1)
        cache.removeValue(for: "a")
        #expect(cache.totalCost == 0 && cache.count == 0 && cache.evictions == 0)
    }

    /// Host images stay under the surface's limits however many a host hands it, and one evicted comes back from
    /// the provider when it is drawn again.
    @MainActor @Test func hostImagesStayUnderTheLimitsAndComeBackFromTheProvider() throws {
        let surface = try #require(ListSurface(presenter: ListFixturePresenter(), motion: .none, scale: 2))
        surface.imageCacheLimits = .init(bytes: 4 * 64 * 64 * 4, count: 100)
        func picture() -> CGImage {
            let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            return context.makeImage()!
        }
        for index in 0..<50 {
            surface.renderer.atlas.beginFrame()
            surface.setImage(picture(), forKey: "avatar-\(index)")
        }
        let usage = surface.imageCacheUsage
        #expect(usage.bytes <= 4 * 64 * 64 * 4)
        #expect(usage.count <= 4)
        #expect(usage.evictions >= 46)

        var asked: [String] = []
        surface.imageProvider = { key in asked.append(key); return picture() }
        surface.renderer.atlas.beginFrame()
        #expect(surface.renderer.atlas.image("avatar-0") != nil)
        #expect(asked == ["avatar-0"])
        // Held again now: the next draw does not ask.
        #expect(surface.renderer.atlas.image("avatar-0") != nil)
        #expect(asked == ["avatar-0"])
    }
}
