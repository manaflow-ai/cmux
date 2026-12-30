import CoreGraphics
@testable import CmuxNextDesign
import Testing

@MainActor
struct BrailleSpinnerImageCacheTests {
    private static func makeStubImage() throws -> CGImage {
        let space = CGColorSpaceCreateDeviceGray()
        let context = try #require(
            CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 2,
                      space: space, bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        )
        return try #require(context.makeImage())
    }

    @Test func fifoCacheEvictsOldestKeyWithoutWipingRecentKeys() throws {
        var cache = BrailleSpinnerImage.Cache(maxEntries: 3)
        let k1 = BrailleSpinnerImage.Key(pixels: 12, scale: 1, family: nil)
        let k2 = BrailleSpinnerImage.Key(pixels: 14, scale: 1, family: nil)
        let k3 = BrailleSpinnerImage.Key(pixels: 16, scale: 2, family: nil)
        let k4 = BrailleSpinnerImage.Key(pixels: 18, scale: 2, family: "Menlo")

        let i1 = [try Self.makeStubImage()]
        let i2 = [try Self.makeStubImage()]
        let i3 = [try Self.makeStubImage()]
        let i4 = [try Self.makeStubImage()]

        cache.insert(i1, for: k1)
        cache.insert(i2, for: k2)
        cache.insert(i3, for: k3)
        #expect(cache.count == 3)

        cache.insert(i4, for: k4)
        #expect(cache.count == 3)
        #expect(cache.value(for: k1) == nil)
        #expect(cache.value(for: k2)?.first === i2.first)
        #expect(cache.value(for: k3)?.first === i3.first)
        #expect(cache.value(for: k4)?.first === i4.first)
    }

    @Test func updatingExistingKeyDoesNotEvictSiblingOrDuplicateOrder() throws {
        var cache = BrailleSpinnerImage.Cache(maxEntries: 2)
        let k1 = BrailleSpinnerImage.Key(pixels: 12, scale: 1, family: nil)
        let k2 = BrailleSpinnerImage.Key(pixels: 14, scale: 1, family: nil)
        let k3 = BrailleSpinnerImage.Key(pixels: 16, scale: 2, family: nil)

        let first = [try Self.makeStubImage()]
        let updated = [try Self.makeStubImage()]
        let second = [try Self.makeStubImage()]
        let third = [try Self.makeStubImage()]

        cache.insert(first, for: k1)
        cache.insert(second, for: k2)
        cache.insert(updated, for: k1)
        #expect(cache.count == 2)
        #expect(cache.value(for: k1)?.first === updated.first)
        #expect(cache.value(for: k2)?.first === second.first)

        cache.insert(third, for: k3)
        #expect(cache.count == 2)
        #expect(cache.value(for: k1) == nil)
        #expect(cache.value(for: k2)?.first === second.first)
        #expect(cache.value(for: k3)?.first === third.first)
    }

    @Test func sustainedChurnCompactsCursorAndImagesHitCache() throws {
        var cache = BrailleSpinnerImage.Cache(maxEntries: 4)
        let stub = [try Self.makeStubImage()]
        for px in 10..<90 {
            cache.insert(stub, for: BrailleSpinnerImage.Key(pixels: px, scale: 2, family: nil))
        }
        #expect(cache.count == 4)
        #expect(cache.value(for: BrailleSpinnerImage.Key(pixels: 10, scale: 2, family: nil)) == nil)
        #expect(cache.value(for: BrailleSpinnerImage.Key(pixels: 89, scale: 2, family: nil)) != nil)

        let first = BrailleSpinnerImage.images(side: 12, scale: 2, family: nil)
        let second = BrailleSpinnerImage.images(side: 12, scale: 2, family: nil)
        #expect(first.count == BrailleSpinnerImage.frames.count)
        #expect(second.count == first.count)
        #expect(first.first === second.first)
    }
}
