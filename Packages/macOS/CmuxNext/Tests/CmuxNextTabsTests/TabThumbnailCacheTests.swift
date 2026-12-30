import CoreGraphics
@testable import CmuxNextTabs
import Testing

struct TabThumbnailCacheTests {
    private static func makeImage(width: Int, height: Int) throws -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        return try #require(context.makeImage())
    }

    @Test func lruEvictionAndTouchOrderRespectMaxCountAndBytes() throws {
        let img1 = try Self.makeImage(width: 4, height: 4)   // 64 B
        let img2 = try Self.makeImage(width: 4, height: 4)   // 64 B
        let img3 = try Self.makeImage(width: 4, height: 4)   // 64 B
        let img4 = try Self.makeImage(width: 4, height: 4)   // 64 B

        var cache = TabThumbnailCache(maxCount: 3, maxBytes: 1024)
        cache.insert(img1, for: "t1")
        cache.insert(img2, for: "t2")
        cache.insert(img3, for: "t3")
        #expect(cache.count == 3)
        #expect(cache.bytes == TabThumbnailCache.size(of: img1) * 3)

        // Touching "t1" promotes it to MRU so "t2" is evicted next.
        let touchedT1 = cache.image(for: "t1")
        #expect(touchedT1 === img1)
        cache.insert(img4, for: "t4")
        #expect(cache.count == 3)
        let evictedT2 = cache.image(for: "t2")
        #expect(evictedT2 == nil)
        let keptT1 = cache.image(for: "t1")
        #expect(keptT1 === img1)
        let keptT3 = cache.image(for: "t3")
        #expect(keptT3 === img3)
        let keptT4 = cache.image(for: "t4")
        #expect(keptT4 === img4)
    }

    @Test func keepOnlyAndUpdateMaintainExactBytesAndOrder() throws {
        let small = try Self.makeImage(width: 2, height: 2)  // 16 B
        let large = try Self.makeImage(width: 8, height: 8)  // 256 B
        let smallBytes = TabThumbnailCache.size(of: small)
        let largeBytes = TabThumbnailCache.size(of: large)

        var cache = TabThumbnailCache(maxCount: 10, maxBytes: largeBytes + smallBytes)
        cache.insert(small, for: "a")
        cache.insert(small, for: "b")
        cache.insert(small, for: "c")
        #expect(cache.bytes == smallBytes * 3)

        // Replacing "a" with a large image promotes "a" and evicts "b" to satisfy maxBytes.
        cache.insert(large, for: "a")
        #expect(cache.count == 2)
        #expect(cache.bytes == largeBytes + smallBytes)
        let evictedB = cache.image(for: "b")
        #expect(evictedB == nil)
        let keptA = cache.image(for: "a")
        #expect(keptA === large)
        let keptC = cache.image(for: "c")
        #expect(keptC === small)

        // keep(only:) drops closed tabs in O(N) while preserving surviving byte accounting.
        cache.keep(only: ["a"])
        #expect(cache.count == 1)
        #expect(cache.bytes == largeBytes)
        let droppedC = cache.image(for: "c")
        #expect(droppedC == nil)
        let survivingA = cache.image(for: "a")
        #expect(survivingA === large)

        cache.removeAll()
        #expect(cache.count == 0)
        #expect(cache.bytes == 0)
    }
}
