import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct HoverCardAccessoryAndWallpaperTintCacheTests {
    @Test func hoverCardAccessoryCachesPercentSizeAcrossIntrinsicSizeAndLayout() throws {
        let view = HoverCardAccessoryView(frame: NSRect(x: 0, y: 0, width: 80, height: 18))
        view.accessory = .ring(0.42, tone: .working)
        let first = view.intrinsicContentSize
        let cached = try #require(view.cachedPercentSize)
        #expect(cached.text == view.percentLabel.stringValue)
        #expect(view.intrinsicContentSize == first)

        view.layoutSubtreeIfNeeded()
        #expect(view.cachedPercentSize?.size == cached.size)

        view.accessory = .ring(0.99, tone: .attention)
        let updated = view.intrinsicContentSize
        #expect(view.cachedPercentSize?.text == view.percentLabel.stringValue)
        #expect(updated.width > 0)
    }

    @Test func wallpaperTintComputesAverageAndBandsWithSharedColorSpace() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let image = try #require(ctx.makeImage())
        let avg = try #require(WallpaperTint.average(of: image))
        #expect(abs(avg.blue - 0.75) < 0.05)
        let bands = WallpaperTint.bands(of: image, count: 4)
        #expect(bands.count == 4)
    }
}
