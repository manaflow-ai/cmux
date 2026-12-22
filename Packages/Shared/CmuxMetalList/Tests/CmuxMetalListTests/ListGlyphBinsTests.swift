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

    /// A one-glyph line drawn by `CTLineDraw` with its pen at `x` pixels (the raster origin test's reference path).
    static func lineImage(_ font: CTFont, _ text: String, x: CGFloat, scale: CGFloat) -> [UInt8] {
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
            context.scaleBy(x: scale, y: scale)
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            context.textPosition = CGPoint(x: x / scale, y: 12 / scale)
            CTLineDraw(line, context)
        }
        return bytes
    }

    /// Which side of a bin's edge CoreGraphics puts a pen a little short of it or past it: whether it rounds pens to
    /// a grid first (the atlas rounds to 1/64 pixel, `ListRenderer.pen`) or bins the exact position.
    @Test func coreGraphicsBinsAPenNearAnEdge() throws {
        let font = try #require(CTFontCreateUIFontForLanguage(.system, 13, nil))
        var unit = Array("o".utf16)
        var glyph = CGGlyph(0)
        #expect(CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1))
        for scale in [CGFloat(1), 2, 3] {
            let marks: [CGFloat] = [10, 10 + 1.0 / 3, 10.5, 10 + 2.0 / 3, 11]
            let glyphs = marks.map { Self.image(font, glyph, x: $0, scale: scale) }
            let lines = marks.map { Self.lineImage(font, "o", x: $0, scale: scale) }
            for edge in [10 + 1.0 / 3, 10.5, 10 + 2.0 / 3, 11] as [CGFloat] {
                var row: [String] = []
                for d in [-1.0 / 64, -1.0 / 128, -1.0 / 512, -1.0 / 4096, 0, 1.0 / 4096, 1.0 / 512, 1.0 / 128] as [CGFloat] {
                    let g = glyphs.firstIndex(of: Self.image(font, glyph, x: edge + d, scale: scale)).map(String.init) ?? "?"
                    let l = lines.firstIndex(of: Self.lineImage(font, "o", x: edge + d, scale: scale)).map(String.init) ?? "?"
                    let pen = ListRenderer.pen(Double(edge + d))
                    row.append(String(format: "%+.5f:%@/%@(pen %.0f+%d)", Double(d), g, l, pen.whole, pen.subpixel))
                }
                print("METALEDGE @\(Int(scale))x edge=\(String(format: "%.4f", Double(edge))) marks(10,1/3,1/2,2/3,11) " + row.joined(separator: " "))
            }
        }
    }
}
