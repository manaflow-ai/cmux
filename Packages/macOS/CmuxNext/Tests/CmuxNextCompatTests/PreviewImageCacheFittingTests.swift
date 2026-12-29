import CoreGraphics
@testable import CmuxNextCompat
import Testing

@Suite struct PreviewImageCacheFittingTests {
    @Test func fittedScalesLargeImageDownAndPreservesSmallImage() throws {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = ctx.makeImage() else {
            Issue.record("Failed to create test CGImage")
            return
        }
        let fitted = PreviewImageCache.fitted(image, CGSize(width: 60, height: 60))
        #expect(fitted.width == 60)
        #expect(fitted.height == 30)

        let unchanged = PreviewImageCache.fitted(image, CGSize(width: 200, height: 200))
        #expect(unchanged === image)
    }
}
