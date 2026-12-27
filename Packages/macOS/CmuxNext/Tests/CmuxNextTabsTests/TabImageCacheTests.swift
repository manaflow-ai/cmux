import CoreGraphics
@testable import CmuxNextTabs
import Testing

/// The strip compares tab images by identity: one wrapper per tab while its picture is the same.
@MainActor @Suite struct TabImageCacheTests {
    static func picture() -> CGImage {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    @Test func theSamePictureKeepsItsWrapperAndANewOneGetsANewOne() {
        let cache = TabImageCache(), first = Self.picture(), second = Self.picture()
        let wrapped = cache.image("t", first)
        #expect(cache.image("t", first) === wrapped)
        #expect(cache.image("t", second) !== wrapped)
        #expect(cache.image("t", nil) == nil)
        cache.remove("t")
        #expect(cache.image("t", first) !== wrapped)
    }
}
