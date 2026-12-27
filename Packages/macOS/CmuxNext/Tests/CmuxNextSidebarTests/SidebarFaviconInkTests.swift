import CoreGraphics
@testable import CmuxNextSidebar
import Testing

nonisolated struct SidebarFaviconInkTests {
    private static func solidImage(r: UInt8, g: UInt8, b: UInt8, a: UInt8, side: Int = 32) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = ctx.data
        else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        for idx in 0..<(side * side) {
            let off = idx * 4
            pixels[off] = r
            pixels[off + 1] = g
            pixels[off + 2] = b
            pixels[off + 3] = a
        }
        return ctx.makeImage()
    }

    @Test func opaqueMonochromeMatchesExactRelativeLuminance() throws {
        let dark = try #require(Self.solidImage(r: 24, g: 24, b: 24, a: 255))
        let darkInk = try #require(SidebarFaviconInk.measure(dark))
        let expectedDark = SidebarFaviconInk.relativeLuminance(24.0 / 255.0, 24.0 / 255.0, 24.0 / 255.0)
        #expect(darkInk.isMonochrome)
        #expect(abs(darkInk.luminance - expectedDark) < 1e-12)

        let white = try #require(Self.solidImage(r: 255, g: 255, b: 255, a: 255))
        let whiteInk = try #require(SidebarFaviconInk.measure(white))
        #expect(whiteInk.isMonochrome)
        #expect(abs(whiteInk.luminance - 1.0) < 1e-12)
    }

    @Test func chromaThresholdBoundaryMatchesOpaqueFastPath() throws {
        // Delta 45 => 45 / 255 = 0.17647 <= 0.18 (monochrome).
        let borderMono = try #require(Self.solidImage(r: 145, g: 100, b: 100, a: 255))
        let monoInk = try #require(SidebarFaviconInk.measure(borderMono))
        #expect(monoInk.isMonochrome)

        // Delta 46 => 46 / 255 = 0.18039 > 0.18 (coloured).
        let borderColor = try #require(Self.solidImage(r: 146, g: 100, b: 100, a: 255))
        let colorInk = try #require(SidebarFaviconInk.measure(borderColor))
        #expect(!colorInk.isMonochrome)
    }

    @Test func semiTransparentAndTransparentPixelsBehaveIdentically() throws {
        // Premultiplied grey at alpha 192 (r=g=b=96 => unpremultiplied 0.5).
        let semi = try #require(Self.solidImage(r: 96, g: 96, b: 96, a: 192))
        let semiInk = try #require(SidebarFaviconInk.measure(semi))
        let expectedSemi = SidebarFaviconInk.relativeLuminance(0.5, 0.5, 0.5)
        #expect(semiInk.isMonochrome)
        #expect(abs(semiInk.luminance - expectedSemi) < 1e-9)

        let clear = try #require(Self.solidImage(r: 0, g: 0, b: 0, a: 0))
        #expect(SidebarFaviconInk.measure(clear) == nil)
    }
}
