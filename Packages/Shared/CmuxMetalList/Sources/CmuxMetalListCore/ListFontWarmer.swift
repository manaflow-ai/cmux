// A font's first glyph drawn off the main thread, so the atlas's first rasterization in that font finds it ready.
import CoreGraphics
import CoreText
import Foundation

/// Draws glyphs once, off the main thread, in each font a list meets for the first time. A fallback font's first glyph
/// (an emoji, a CJK title) waited 40 to 46 ms off the CPU on the main thread as the atlas rasterized it mid-fling: the
/// font opened then, and the frame missed three refreshes (the n500 and n5000 fling benches at bc5623db,
/// `LISTBENCH-SLOWBUILD glyph=2/46ms` with 2 ms of the main thread's CPU in that tick). Drawn here first, the atlas's
/// own rasterization is CPU only. The pixels drawn here are thrown away: the atlas draws its own, as before.
public final class ListFontWarmer: @unchecked Sendable {
    /// The process's warmer: rows lay out on any thread, and a font opened once is open for every list.
    public static let shared = ListFontWarmer()

    private let lock = NSLock()
    private var warmed: Set<String> = []
    private let queue: DispatchQueue
    /// After each font's glyphs are drawn, with its PostScript name (tests).
    public var onWarmed: (@Sendable (String) -> Void)?

    public init(queue: DispatchQueue = DispatchQueue(label: "cmux.list.font-warm", qos: .utility)) {
        self.queue = queue
    }

    /// Text a workspace's name commonly carries outside the system font: emoji, Chinese, Japanese and Korean. Each
    /// falls back to its own font, opened once, at the list's creation (`warmFallbacks(for:)`).
    public static let fallbackSamples = "\u{1F680}\u{2705}\u{4FEE}\u{6B63}\u{30D3}\u{30EB}\u{30C9}\u{D55C}\u{AE00}"

    /// The first time `font` is met, its `glyphs` are drawn on the warmer's queue. True when this call started a warm.
    @discardableResult
    public func warm(_ font: CTFont, glyphs: [CGGlyph]) -> Bool {
        let name = CTFontCopyPostScriptName(font) as String
        lock.lock()
        let isNew = warmed.insert(name).inserted
        lock.unlock()
        guard isNew, !glyphs.isEmpty else { return false }
        let onWarmed = onWarmed
        queue.async {
            Self.draw(font, glyphs: glyphs)
            onWarmed?(name)
        }
        return true
    }

    /// At a list's creation: the fonts `base` falls back to for `fallbackSamples`, found and warmed on the warmer's
    /// queue (finding a fallback can open a font too). Nothing here runs on the calling thread.
    public func warmFallbacks(for base: CTFont) {
        queue.async { [self] in _ = fallbacksWarmed(for: base) }
    }

    /// `warmFallbacks(for:)` on the calling thread: each fallback font is warmed (on the queue) with the sample's
    /// glyphs in it. Returns the fonts' PostScript names.
    @discardableResult
    public func fallbacksWarmed(for base: CTFont) -> [String] {
        let text = Self.fallbackSamples as NSString
        var names: [String] = []
        var location = 0
        while location < text.length {
            let range = CFRange(location: location, length: text.length - location)
            let font = CTFontCreateForString(base, text as CFString, range)
            // The run of the sample this font covers, from `location` on.
            var length = 0
            var glyphs: [CGGlyph] = []
            while location + length < text.length {
                let unit = text.rangeOfComposedCharacterSequence(at: location + length)
                var chars = [UniChar](repeating: 0, count: unit.length)
                text.getCharacters(&chars, range: unit)
                var found = [CGGlyph](repeating: 0, count: unit.length)
                guard CTFontGetGlyphsForCharacters(font, chars, &found, unit.length), found[0] != 0 else { break }
                glyphs.append(found[0])
                length += unit.length
            }
            if length == 0 { length = text.rangeOfComposedCharacterSequence(at: location).length }
            if !glyphs.isEmpty {
                names.append(CTFontCopyPostScriptName(font) as String)
                warm(font, glyphs: glyphs)
            }
            location += length
        }
        return names
    }

    /// Draws `glyphs` as the atlas would (a colour font in BGRA, any other as coverage), into a context thrown away.
    private static func draw(_ font: CTFont, glyphs: [CGGlyph]) {
        let isColor = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        let side = Int(ceil(CTFontGetSize(font) * 3)) + 8
        let context: CGContext?
        if isColor {
            context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)
        } else {
            context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        }
        guard let context else { return }
        context.scaleBy(x: 3, y: 3)
        for glyph in glyphs {
            var one = glyph
            var origin = CGPoint(x: 1, y: 1)
            CTFontDrawGlyphs(font, &one, &origin, 1, context)
        }
    }
}
