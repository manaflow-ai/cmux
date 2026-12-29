import AppKit
@testable import CmuxNextDesign
import Testing

@Suite("NSWindow.masked zero-copy pixel compositing")
struct WindowSnapshotMaskedZeroCopyTests {
    @Test("composites opaque coverage pixels from image and preserves translucent coverage pixels")
    func compositesOpaqueAndTranslucentRegions() throws {
        let side = 16
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        func makeImage(_ draw: (CGContext) -> Void) throws -> CGImage {
            let ctx = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                             bytesPerRow: side * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            draw(ctx)
            return try #require(ctx.makeImage())
        }
        let composite = try makeImage { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        let coverage = try makeImage { ctx in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: side / 2, height: side))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
            ctx.fill(CGRect(x: side / 2, y: 0, width: side / 2, height: side))
        }
        let masked = try #require(NSWindow.masked(composite, by: coverage))
        #expect(masked.width == side && masked.height == side)
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        try bytes.withUnsafeMutableBytes { buf in
            let ctx = try #require(CGContext(data: buf.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                             bytesPerRow: side * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(masked, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        let row = (side / 2) * side
        let opaquePixel = Array(bytes[(row + 2) * 4..<(row + 2) * 4 + 4])
        let translucentPixel = Array(bytes[(row + side - 2) * 4..<(row + side - 2) * 4 + 4])
        #expect(opaquePixel == [0, 0, 255, 255])
        #expect(translucentPixel[0] >= 120 && translucentPixel[2] <= 2 && translucentPixel[3] >= 120 && translucentPixel[3] <= 135)
    }
}
