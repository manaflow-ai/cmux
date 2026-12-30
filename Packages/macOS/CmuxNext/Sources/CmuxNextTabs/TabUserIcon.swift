import AppKit
import CmuxNextDesign
import CoreText

/// The icon a user set on a tab (ICON-PICKER-ALL-EMOJI-AND-SF-SYMBOLS), as the
/// strip draws it: an emoji becomes a full-color image (drawn as is, like a
/// favicon), an SF Symbol stays a tinted symbol, a stored image or SVG asset is
/// the image `asset` draws (the App reads it from the tab's daemon). Nil for no
/// icon, an invalid wire string, a symbol this Mac cannot draw (a newer
/// system's name), or an asset not read yet, so the tab keeps its kind icon.
public struct TabUserIcon {
    public static let shared = TabUserIcon()

    public init() {}

    /// Pixels of the side of a drawn emoji: the icon box at 3x, so it stays sharp at every scale.
    static let emojiPixels = 48

    public func icon(_ wire: String?, asset: (String) -> TabImage? = { _ in nil }) -> TabIcon? {
        switch IconValue(wire: wire) {
        case .emoji(let text)?: TabUserIconImages.shared.emoji(text).map { .image($0) }
        case .symbol(let name)?: TabUserIconImages.shared.draws(symbol: name) ? .symbol(name) : nil
        case .image?, .svg?: wire.flatMap(asset).map { .image($0) }
        case nil: nil
        }
    }
}

/// Drawn emoji and known symbol names, cached (a tab strip snapshot runs on
/// every model change, so neither is recomputed per snapshot).
final class TabUserIconImages {
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let defaultEmojiFont = CTFontCreateWithName("AppleColorEmoji" as CFString, CGFloat(TabUserIcon.emojiPixels) * 0.8, nil)
    static let shared = TabUserIconImages()
    private let limit: Int
    private var emoji: [String: TabImage] = [:]
    private var emojiOrder: [String] = []
    private var symbols: [String: Bool] = [:]
    private var symbolOrder: [String] = []
    private(set) var symbolLookupCount = 0
    private(set) var emojiDrawCount = 0
    var symbolCacheCount: Int { symbols.count }
    var emojiCacheCount: Int { emoji.count }

    init(limit: Int = 256) {
        self.limit = max(1, limit)
    }

    func draws(symbol name: String) -> Bool {
        if let known = symbols[name] { return known }
        symbolLookupCount += 1
        let draws = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        if symbolOrder.count >= limit {
            let evicted = symbolOrder.removeFirst()
            symbols.removeValue(forKey: evicted)
        }
        symbolOrder.append(name)
        symbols[name] = draws
        return draws
    }

    func emoji(_ text: String) -> TabImage? {
        if let cached = emoji[text] { return cached }
        emojiDrawCount += 1
        guard let image = Self.draw(text, pixels: TabUserIcon.emojiPixels) else { return nil }
        let tabImage = TabImage(image)
        if emojiOrder.count >= limit {
            let evicted = emojiOrder.removeFirst()
            emoji.removeValue(forKey: evicted)
        }
        emojiOrder.append(text)
        emoji[text] = tabImage
        return tabImage
    }

    /// `text` in the system emoji font, centered on a clear square of `pixels`.
    static func draw(_ text: String, pixels: Int) -> CGImage? {
        guard let space = srgbSpace,
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = CGFloat(pixels)
        // Apple Color Emoji's glyph box is about 1.2 em tall; 0.8 em fills the square.
        let font = pixels == TabUserIcon.emojiPixels ? defaultEmojiFont : CTFontCreateWithName("AppleColorEmoji" as CFString, side * 0.8, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        context.textPosition = CGPoint(x: (side - bounds.width) / 2 - bounds.minX, y: (side - bounds.height) / 2 - bounds.minY)
        CTLineDraw(line, context)
        return context.makeImage()
    }
}
