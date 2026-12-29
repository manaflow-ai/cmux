import CoreGraphics
@testable import CmuxNextBridge
import Testing

@Suite struct ThumbnailStatsGraySpaceTests {
    @Test func measuredComputesMeanAndVarianceWithoutDoubleArrayAllocation() throws {
        let space = CGColorSpaceCreateDeviceGray()
        let ctx = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
                                         space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue))
        ctx.setFillColor(gray: 0.5, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let image = try #require(ctx.makeImage())
        let stats = try #require(ThumbnailStats.measured(image))
        #expect(abs(stats.mean - 127.5) < 2.0)
        #expect(stats.variance < 1.0)
    }
}
