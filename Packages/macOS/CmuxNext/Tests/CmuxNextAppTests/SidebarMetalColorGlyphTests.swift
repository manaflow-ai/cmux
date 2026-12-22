import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import QuartzCore
import Testing

/// A line with a color glyph (an emoji) draws as the row's label shows it: a ``ChromeTextLayer`` or a ``ChromeLabel``
/// shows its ink through its glyphs' coverage, so the emoji is a silhouette in the ink.
///
/// Regression: the Metal list drew such a line as text, in the emoji's own colors, while the row views showed the
/// ink's silhouette: the bench stills' "nightly rename ✅" row (cmux23, every state, max channel difference 225-228,
/// about 0.3% of the sidebar's pixels).
@MainActor
struct SidebarMetalColorGlyphTests {
    static let ink = CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)

    static func textLayer(_ string: String) -> ChromeTextLayer {
        let layer = ChromeTextLayer()
        layer.contentsScale = 2
        layer.font = .systemFont(ofSize: 13)
        layer.foregroundColor = ink
        layer.string = string
        layer.frame = CGRect(x: 0, y: 0, width: 160, height: 18)
        return layer
    }

    @Test func onlyALineWithAColorGlyphIsFlagged() {
        let fonts = ListFontRegistry()
        let font = NSFont.systemFont(ofSize: 13)
        let emoji = ListTextLine.make("nightly rename ✅", font: font, fonts: fonts)
        let plain = ListTextLine.make("nightly rename", font: font, fonts: fonts)
        #expect(SidebarMetalLayerCompiler.hasColorGlyphs(emoji, fonts: fonts), "an emoji's line was not flagged")
        #expect(!SidebarMetalLayerCompiler.hasColorGlyphs(plain, fonts: fonts), "a plain line was flagged")
    }

    @Test func anEmojiDrawsAsTheInksSilhouette() throws {
        let plain = Self.textLayer("a")
        let emoji = Self.textLayer("a ✅")
        let plainImage = try #require(SidebarMetalLayerCompiler.inkedGlyphs(of: plain, size: plain.bounds.size, scale: 2))
        let emojiImage = try #require(SidebarMetalLayerCompiler.inkedGlyphs(of: emoji, size: emoji.bounds.size, scale: 2))
        let plainCount = Self.opaque(plainImage)
        let emojiCount = Self.opaque(emojiImage)
        print("METALEMOJI opaque plain=\(plainCount.opaque) emoji=\(emojiCount.opaque) tinted=\(emojiCount.tinted)")
        // The emoji is a filled rounded square about 15 pt a side: hundreds of opaque pixels at 2x.
        #expect(emojiCount.opaque - plainCount.opaque > 300, "the emoji drew no silhouette")
        #expect(emojiCount.tinted == 0, "\(emojiCount.tinted) opaque pixels show a color other than the ink")
    }

    /// The line is 160 pt, 320 pixels at 2x: wider than the atlas keeps one picture (`atlasSide`), so it draws as tiles.
    /// Regression: the picture of a title had no key in the atlas, and the line drew as colored text after all.
    @Test func theCompilerDrawsAnEmojisLineAsAPicture() {
        func compiled(_ string: String) -> SidebarMetalLayerCompiler {
            let view = NSView(frame: CGRect(x: 0, y: 0, width: 160, height: 18))
            view.wantsLayer = true
            view.layer?.addSublayer(Self.textLayer(string))
            var compiler = SidebarMetalLayerCompiler(origin: .zero, scale: 2, images: SidebarMetalImages())
            var builder = ListDisplayBuilder(context: ListLayoutContext(width: 160, scale: 2, appearance: ListAppearance(),
                                                                        fonts: ListFontRegistry()))
            compiler.compile(view, into: &builder)
            return compiler
        }
        let emoji = compiled("nightly rename ✅"), plain = compiled("nightly rename")
        #expect(emoji.texts == 1 && emoji.pictures >= 1 && emoji.dropped == 0,
                "an emoji's line drew \(emoji.pictures) pictures, \(emoji.dropped) dropped")
        #expect(plain.texts == 1 && plain.pictures == 0, "a plain line drew \(plain.pictures) pictures")
    }

    /// Pixels at least 200 of 255 opaque, and those of them whose color is not the ink's grey (channels apart).
    static func opaque(_ image: CGImage) -> (opaque: Int, tinted: Int) {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return (0, 0) }
        var opaque = 0, tinted = 0
        for index in stride(from: 0, to: bytes.count, by: 4) where bytes[index + 3] >= 200 {
            opaque += 1
            let channels = bytes[index..<index + 3]
            if Int(channels.max() ?? 0) - Int(channels.min() ?? 0) > 8 { tinted += 1 }
        }
        return (opaque, tinted)
    }
}
