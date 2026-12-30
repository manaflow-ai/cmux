import CmuxNextDesign
@testable import CmuxNextNotifications
import Foundation
import Testing

@MainActor
struct StatusNotificationImageCacheTests {
    @Test func fifoCacheEvictsOldestKeyWithoutWipingRecentBadges() {
        var cache = StatusNotificationImage.Cache(maxEntries: 3)
        let dark = ThemeRGB(hex: 0x1E1E24)
        let k1 = StatusNotificationImage.CacheKey(cacheKey: "waiting", iconSet: .current, surfaceBackground: dark)
        let k2 = StatusNotificationImage.CacheKey(cacheKey: "error", iconSet: .current, surfaceBackground: dark)
        let k3 = StatusNotificationImage.CacheKey(cacheKey: "success", iconSet: .current, surfaceBackground: dark)
        let k4 = StatusNotificationImage.CacheKey(cacheKey: "waiting-perm", iconSet: .shapes, surfaceBackground: dark)

        let d1 = Data([1])
        let d2 = Data([2])
        let d3 = Data([3])
        let d4 = Data([4])

        cache.insert(d1, for: k1)
        cache.insert(d2, for: k2)
        cache.insert(d3, for: k3)
        #expect(cache.count == 3)

        cache.insert(d4, for: k4)
        #expect(cache.count == 3)
        #expect(cache.value(for: k1) == nil)
        #expect(cache.value(for: k2) == d2)
        #expect(cache.value(for: k3) == d3)
        #expect(cache.value(for: k4) == d4)
    }

    @Test func cacheKeyDistinguishesIconSetAndSurfaceBackground() {
        var cache = StatusNotificationImage.Cache(maxEntries: 4)
        let dark = ThemeRGB(hex: 0x111111)
        let light = ThemeRGB(hex: 0xFAFAFA)
        let kDarkCurrent = StatusNotificationImage.CacheKey(cacheKey: "done", iconSet: .current, surfaceBackground: dark)
        let kLightCurrent = StatusNotificationImage.CacheKey(cacheKey: "done", iconSet: .current, surfaceBackground: light)
        let kDarkShapes = StatusNotificationImage.CacheKey(cacheKey: "done", iconSet: .shapes, surfaceBackground: dark)

        cache.insert(Data([10]), for: kDarkCurrent)
        cache.insert(Data([20]), for: kLightCurrent)
        cache.insert(Data([30]), for: kDarkShapes)

        #expect(cache.count == 3)
        #expect(cache.value(for: kDarkCurrent) == Data([10]))
        #expect(cache.value(for: kLightCurrent) == Data([20]))
        #expect(cache.value(for: kDarkShapes) == Data([30]))

        // Updating an existing key keeps count and eviction order intact.
        cache.insert(Data([11]), for: kDarkCurrent)
        #expect(cache.count == 3)
        #expect(cache.value(for: kDarkCurrent) == Data([11]))
    }

    @Test func sustainedChurnCompactsCursorAndLiveDataCachesPng() {
        var cache = StatusNotificationImage.Cache(maxEntries: 4)
        let bg = ThemeRGB(hex: 0x222222)
        for i in 0..<120 {
            let key = StatusNotificationImage.CacheKey(cacheKey: "k-\(i)", iconSet: .current, surfaceBackground: bg)
            cache.insert(Data([UInt8(i & 0xFF)]), for: key)
        }
        #expect(cache.count == 4)
        #expect(cache.value(for: StatusNotificationImage.CacheKey(cacheKey: "k-0", iconSet: .current, surfaceBackground: bg)) == nil)
        #expect(cache.value(for: StatusNotificationImage.CacheKey(cacheKey: "k-119", iconSet: .current, surfaceBackground: bg)) == Data([119]))

        let first = StatusNotificationImage.data(key: "pr83-success", state: .success, kind: nil)
        let second = StatusNotificationImage.data(key: "pr83-success", state: .success, kind: nil)
        #expect(first != nil)
        #expect(first == second)
    }
}
