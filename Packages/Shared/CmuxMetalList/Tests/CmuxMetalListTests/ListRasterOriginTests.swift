@testable import CmuxMetalList
import CmuxMetalListCore
import CoreGraphics
import CoreText
import Foundation
import Testing

/// Text a layer draws into its own bitmap (a `ChromeTextLayer`, a label's glyph mask) and Core Animation composites
/// where the layer is: the Metal list draws it from the layer's raster origin (`ListDrawItem.rasterOrigin`).
@Suite struct ListRasterOriginTests {
    static let text = "Workspace AV Wa To 42 ffi \u{00DC}"
    static let ink = ListColor(hex: 0x1C1C1E)
    static let layerSize = CGSize(width: 200, height: 20)
    static let canvas = CGSize(width: 240, height: 44)
    static let padding: CGFloat = 2
    static let layerY: CGFloat = 12

    final class Origin { var x: CGFloat = 10; var raster = true }

    /// The layer's own bitmap: the line drawn by Core Text at the layer's pen (`padding`, a whole pixel) on the
    /// ascender's pixel, transparent elsewhere.
    static func layerBitmap(_ font: CTFont, scale: CGFloat) -> CGImage? {
        let width = Int(layerSize.width * scale), height = Int(layerSize.height * scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(false)
        context.setShouldSmoothFonts(false)
        context.setAllowsFontSubpixelPositioning(true)
        context.setShouldSubpixelPositionFonts(true)
        context.setAllowsFontSubpixelQuantization(true)
        context.setShouldSubpixelQuantizeFonts(true)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink.cgColor,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let ascender = (CTFontGetAscent(font) * scale).rounded() / scale
        context.textPosition = CGPoint(x: padding, y: layerSize.height - ascender)
        CTLineDraw(line, context)
        return context.makeImage()
    }

    /// The bitmap composited on white with its top-left at (`x`, `layerY`) points, as Core Animation composites a
    /// layer (bilinear between pixels).
    static func composite(_ bitmap: CGImage, x: CGFloat, scale: CGFloat) -> CGImage? {
        guard let context = whiteContext(canvas, scale: scale) else { return nil }
        context.interpolationQuality = .low
        let top = (canvas.height - layerY - layerSize.height) * scale
        context.draw(bitmap, in: CGRect(x: x * scale, y: top, width: CGFloat(bitmap.width), height: CGFloat(bitmap.height)))
        return context.makeImage()
    }

    /// Swept by 1/128 pixel, the layer's text drawn from its raster origin lands on the pixels Core Text's bitmap
    /// composited there shows: exactly from a whole pixel, within the compositing's filtering between pixels. Printed
    /// beside how far the absolute-pen rule (no raster origin) lands.
    @MainActor @Test func textFromARasterOriginLandsWhereALayersBitmapDoes() throws {
        let font = CTFontCreateUIFontForLanguage(.system, 13, nil)
        let ctFont = try #require(font)
        for scale in [CGFloat(2), 3] {
            let origin = Origin()
            let ascender = (CTFontGetAscent(ctFont) * scale).rounded() / scale
            let presenter = DrawingPresenter(height: Self.canvas.height) { b in
                let line = b.line(Self.text, font: ctFont)
                b.text(line, at: CGPoint(x: origin.x + Self.padding, y: Self.layerY + ascender), color: Self.ink,
                       rasterOrigin: origin.raster ? CGPoint(x: origin.x, y: Self.layerY) : nil)
            }
            let surface = try drawingSurface(presenter, width: Self.canvas.width, scale: scale)
            let bitmap = try #require(Self.layerBitmap(ctFont, scale: scale))
            var time = 1.0
            func compare(_ x: CGFloat, raster: Bool) throws -> PixelDiff {
                origin.x = x
                origin.raster = raster
                surface.engine.invalidateAllRows()
                time += 1
                let metal = try #require(surface.renderImage(surface.engine.frame(at: time)))
                let reference = try #require(Self.composite(bitmap, x: x, scale: scale))
                return diff(pixels(metal), pixels(reference))
            }
            var whole: [String] = []
            for j in 0..<6 {
                let result = try compare(10 + CGFloat(j) / scale, raster: true)
                if result.over32 > 0 { whole.append("\(j)px:\(result.max)") }
            }
            if !whole.isEmpty {
                // Where the whole-pixel case differs, for the fleet log: the map, the best whole-image shift, the images.
                origin.x = 10
                origin.raster = true
                surface.engine.invalidateAllRows()
                time += 1
                let metal = try #require(surface.renderImage(surface.engine.frame(at: time)))
                let reference = try #require(Self.composite(bitmap, x: 10, scale: scale))
                let name = "raster-origin@\(Int(scale))x"
                printDifferenceMap(name, pixels(metal), pixels(reference), width: metal.width, height: metal.height,
                                   scale: Int(scale))
                print("METALRASTER \(name) best shift \(bestShift(pixels(metal), pixels(reference), width: metal.width, height: metal.height))")
                // Every glyph's pen in device pixels from the bitmap's left edge, and how near a bin edge it sits.
                let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
                let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: Self.text, attributes: attributes))
                var pens: [String] = []
                for run in (CTLineGetGlyphRuns(ctLine) as? [CTRun]) ?? [] {
                    let count = CTRunGetGlyphCount(run)
                    var positions = [CGPoint](repeating: .zero, count: count)
                    CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
                    for p in positions {
                        let x = (Self.padding + p.x) * scale
                        pens.append(String(format: "%.5f", Double(x)))
                    }
                }
                print("METALRASTER \(name) pens \(pens.joined(separator: " "))")
                writePNG(metal, "\(name)-metal.png")
                writePNG(reference, "\(name)-reference.png")
            }
            var off = 0, legacyOff = 0, worstMean = 0.0, worstMax = 0, legacyWorstMean = 0.0
            var offsets: [String] = []
            for k in 0..<128 {
                let x = 10 + CGFloat(k) / (128 * scale)
                let result = try compare(x, raster: true)
                if result.over32 > 0 {
                    off += 1
                    if offsets.count < 16 { offsets.append("\(k):\(result.max)") }
                }
                worstMean = max(worstMean, result.mean)
                worstMax = max(worstMax, result.max)
                let legacy = try compare(x, raster: false)
                if legacy.over32 > 0 { legacyOff += 1 }
                legacyWorstMean = max(legacyWorstMean, legacy.mean)
            }
            print("METALRASTER @\(Int(scale))x whole-pixel origins that differ: \(whole.count) \(whole.joined(separator: " ")); "
                + "sub-pixel origins that differ: \(off)/128 [\(offsets.joined(separator: " "))] worst mean=\(worstMean) "
                + "max=\(worstMax); absolute pens: \(legacyOff)/128 worst mean=\(legacyWorstMean)")
            #expect(whole.isEmpty, "text from a whole-pixel raster origin differs from the layer's bitmap at \(scale)x")
            #expect(worstMean < 1.0, "a sub-pixel raster origin's mean difference \(worstMean) at \(scale)x")
        }
    }
}
