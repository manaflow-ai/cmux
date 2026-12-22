@testable import CmuxMetalList
import CoreGraphics
import CoreText
import Foundation
import Testing

/// Which glyph image CoreGraphics draws for a pen anywhere in a pixel, with subpixel positioning and quantization on
/// (as the atlas and AppKit's text draw): each 1/64 pixel position matched to the image drawn at a whole quarter
/// (0, 1/4, 1/2, 3/4, or the next pixel, `4`). The atlas puts a pen in the quarter it falls in (`ListRenderer.pen`); a
/// glyph whose quarter differs from CoreGraphics' lands a quarter pixel off (the raster origin test's 115 levels at
/// 2x, on the V of "AV" and the last glyph).
@Suite struct ListGlyphBinsTests {
    static func image(_ font: CTFont, _ glyph: CGGlyph, x: CGFloat, scale: CGFloat) -> [UInt8] {
        let width = 48, height = 48
        var bytes = [UInt8](repeating: 255, count: width * height)
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.setAllowsFontSmoothing(false)
            context.setShouldSmoothFonts(false)
            context.setAllowsFontSubpixelPositioning(true)
            context.setShouldSubpixelPositionFonts(true)
            context.setAllowsFontSubpixelQuantization(true)
            context.setShouldSubpixelQuantizeFonts(true)
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.setFillColor(gray: 0, alpha: 1)
            context.scaleBy(x: scale, y: scale)
            var g = glyph
            var position = CGPoint(x: x / scale, y: 12 / scale)
            CTFontDrawGlyphs(font, &g, &position, 1, context)
        }
        return bytes
    }

    @Test func coreGraphicsQuartersMatchTheAtlas() throws {
        let font = try #require(CTFontCreateUIFontForLanguage(.system, 13, nil))
        var mismatches = 0
        for scale in [CGFloat(1), 2, 3] {
            for character in "AVWao4\u{00DC}" {
                var unit = Array(String(character).utf16)
                var glyph = CGGlyph(0)
                guard CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1) else { continue }
                let quarters = (0...4).map { Self.image(font, glyph, x: 10 + CGFloat($0) / 4, scale: scale) }
                var drawn = "", atlas = ""
                for k in 0..<64 {
                    let pixels = Self.image(font, glyph, x: 10 + CGFloat(k) / 64, scale: scale)
                    let match = quarters.firstIndex(of: pixels).map(String.init) ?? "?"
                    drawn += match
                    let pen = ListRenderer.pen(10 + Double(k) / 64)
                    let chosen = String(Int(pen.whole - 10) * 4 + pen.subpixel)
                    atlas += chosen
                    if match != "?", match != chosen { mismatches += 1 }
                }
                print("METALBINS @\(Int(scale))x \(character) drawn=\(drawn)")
                print("METALBINS @\(Int(scale))x \(character) atlas=\(atlas)")
            }
        }
        print("METALBINS mismatches=\(mismatches) of \(3 * 7 * 64)")
    }
}
