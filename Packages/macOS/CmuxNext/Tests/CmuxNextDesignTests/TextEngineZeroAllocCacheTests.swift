import AppKit
@testable import CmuxNextDesign
import Testing

/// Verifies cached shared paragraph styles and empty/multiline metrics in ``LabelText``, sRGB fast-path
/// parity in ``GlyphMask``, and cached ink width across resizes in ``ChromeTextLayer``.
@MainActor @Suite struct TextEngineZeroAllocCacheTests {
    @Test func labelTextSharesImmutableParagraphStyleForPlainRuns() throws {
        let shape = LabelText.Shape(lines: 1, wraps: false, lineBreak: .byTruncatingTail, alignment: .left,
                                    tightens: false, truncatesLastVisibleLine: true, strategy: [])
        let first = LabelText.paragraphed(NSAttributedString(string: "Alpha"), shape: shape)
        let second = LabelText.paragraphed(NSAttributedString(string: "Beta"), shape: shape)
        let style1 = try #require(first.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let style2 = try #require(second.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style1 === style2)
        #expect(!(style1 is NSMutableParagraphStyle))
    }

    @Test func labelTextEmptyAndMultilineMetricsMatchLaidOutMetrics() {
        let shape = LabelText.Shape(lines: 2, wraps: true, lineBreak: .byWordWrapping, alignment: .left,
                                    tightens: false, truncatesLastVisibleLine: true, strategy: [])
        let font = NSFont.systemFont(ofSize: 13)
        let emptyFast = LabelText.measure(NSAttributedString(), font: font, shape: shape, width: nil, scale: 2)
        let emptyFull = LabelText.laidOutMetrics(NSAttributedString(), font: font, shape: shape, width: nil, scale: 2)
        #expect(emptyFast == emptyFull)

        let multi = NSAttributedString(string: "First line of text   \nSecond line of text   \nThird line", attributes: [.font: font])
        let measured = LabelText.measure(multi, font: font, shape: shape, width: 120, scale: 2)
        #expect(measured.size.width > 0)
        #expect(measured.size.height > emptyFast.size.height)
        #expect(measured.firstBaseline > 0)
    }

    @Test func glyphMaskWeightMatchesAcrossSRGBFastPathAndConvertedColors() throws {
        let srgb = CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        let p3Space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let p3 = try #require(srgb.converted(to: p3Space, intent: .defaultIntent, options: nil))
        #expect(GlyphMask.weight(of: srgb) == GlyphMask.weight(of: p3))
    }

    @Test func chromeTextLayerCachesInkWidthAcrossResizesAndClearsOnTextChange() throws {
        let layer = ChromeTextLayer()
        layer.contentsScale = 2
        layer.string = "Short"
        layer.bounds = CGRect(x: 0, y: 0, width: 200, height: 20)
        // Force initial glyph rasterization via sublayer mask display.
        layer.sublayers?.first?.mask?.display()
        #expect(layer.cachedInkWidth == nil)

        // Resizing checks keepsGlyphs(from:) and caches inkWidth.
        layer.bounds = CGRect(x: 0, y: 0, width: 240, height: 20)
        let first = try #require(layer.cachedInkWidth)
        #expect(first > 0)

        layer.bounds = CGRect(x: 0, y: 0, width: 260, height: 20)
        #expect(layer.cachedInkWidth == first)

        layer.string = "Much longer title"
        #expect(layer.cachedInkWidth == nil)
    }
}
