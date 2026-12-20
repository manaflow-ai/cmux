#if os(macOS)
@testable import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Metal
import Testing

/// Glyph weight where the atlas meets the system's text drawing: Mac font smoothing thickens stems by how light the
/// text is against its background, so light mode's glyphs must carry the ink CoreText gives dark text on white, as
/// AppKit and the React pane draw it. 9fd0e4a rasterized every glyph light on dark and its light-mode text drew
/// about a quarter heavier than React's (verifier, mean ink over the same paragraph).
@Suite("Glyph weight")
struct GlyphWeightTests {
    @Test func lightModeGlyphsWeighWhatCoreTextDrawsDarkOnWhite() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let fonts = TranscriptFonts(metrics: .mac)
        let atlas = try #require(GlyphAtlas(device: device, fonts: fonts, scale: 2))
        atlas.setLightText(false)
        let id = fonts.id(of: fonts.body)
        var glyph = CGGlyph(0)
        var character = UniChar(UInt8(ascii: "e"))
        #expect(CTFontGetGlyphsForCharacters(fonts.body, &character, &glyph, 1))
        let entry = try #require(atlas.entry(font: id, glyph: glyph, subpixel: 0))

        var atlasPixels = [UInt8](repeating: 0, count: Int(entry.width) * Int(entry.height))
        atlas.mono.getBytes(&atlasPixels, bytesPerRow: Int(entry.width),
                            from: MTLRegionMake2D(Int(entry.x), Int(entry.y), Int(entry.width), Int(entry.height)),
                            mipmapLevel: 0)
        let atlasInk = atlasPixels.reduce(0) { $0 + Int($1) }

        // CoreText's own drawing of the glyph: black ink on an opaque white bitmap, smoothed, in the same cell.
        let width = Int(entry.width), height = Int(entry.height)
        var reference = [UInt8](repeating: 0, count: width * height)
        let drawn = reference.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setAllowsFontSmoothing(true)
            context.setShouldSmoothFonts(true)
            context.setAllowsFontSubpixelPositioning(true)
            context.setShouldSubpixelPositionFonts(true)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(gray: 0, alpha: 1)
            context.scaleBy(x: 2, y: 2)
            // The atlas's pen: the cell's left edge is `left` pixels from it, its bottom `top - height` below it.
            var position = CGPoint(x: -CGFloat(entry.left) / 2, y: (CGFloat(height) - CGFloat(entry.top)) / 2)
            CTFontDrawGlyphs(fonts.body, &glyph, &position, 1, context)
            return true
        }
        #expect(drawn)
        let referenceInk = reference.reduce(0) { $0 + 255 - Int($1) }
        #expect(referenceInk > 0)
        #expect(abs(atlasInk - referenceInk) <= referenceInk / 50,
                "light-mode glyph ink \(atlasInk), CoreText dark on white \(referenceInk)")
    }
}
#endif
