import AppKit
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CmuxNextBrowser

@Suite("BrowserFaviconLoader ImageIO downsampling")
struct BrowserFaviconDownsampleTests {
    private static func makePNG(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    @Test("Downsamples 1024px raster favicon to <= 64px at 16pt")
    func downsamplesOversizedFavicon() throws {
        let large = try Self.makePNG(width: 1024, height: 1024)
        let decoded = try #require(BrowserFaviconLoader.decode(large))
        let cgImage = try #require(decoded.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(cgImage.width == BrowserFaviconLoader.maximumPixels)
        #expect(cgImage.height == BrowserFaviconLoader.maximumPixels)
        #expect(decoded.size == NSSize(width: 16, height: 16))
    }

    @Test("Preserves small 16px raster favicon without upscaling")
    func preservesSmallFavicon() throws {
        let small = try Self.makePNG(width: 16, height: 16)
        let decoded = try #require(BrowserFaviconLoader.decode(small))
        let cgImage = try #require(decoded.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(cgImage.width == 16)
        #expect(cgImage.height == 16)
        #expect(decoded.size == NSSize(width: 16, height: 16))
    }
}
