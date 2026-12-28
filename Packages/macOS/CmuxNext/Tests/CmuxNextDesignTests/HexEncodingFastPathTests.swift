import CoreGraphics
@testable import CmuxNextDesign
import CmuxTheme
import Testing

@MainActor
struct HexEncodingFastPathTests {
    @Test func webThemeHexMatchesLowercaseRRGGBBAndClamps() {
        #expect(WebTheme.hex(ThemeRGB(red: 0, green: 0, blue: 0)) == "#000000")
        #expect(WebTheme.hex(ThemeRGB(red: 1, green: 1, blue: 1)) == "#ffffff")
        #expect(WebTheme.hex(ThemeRGB(hex: 0x10ABCD)) == "#10abcd")
        #expect(WebTheme.hex(ThemeRGB(red: -0.5, green: 1.5, blue: 0.5)) == "#00ff80")
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    @Test func windowFrameBrightnessCellsAndMeanMatchExpectedLuminance() throws {
        let side = 16
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let color = try #require(CGColor(colorSpace: space, components: [1, 1, 1, 1]))
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let white = try #require(ctx.makeImage())
        #expect(WindowFrameBrightness.cells(of: white) == String(repeating: "ff", count: 256))
        let reading = WindowFrameBrightness.brightness(of: white)
        #expect(abs(reading.mean - 1.0) < 1e-6)
        #expect(abs(reading.peak - 1.0) < 1e-6)
    }
    #endif
}
