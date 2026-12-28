import AppKit
import CmuxNextDesign

/// Per-bar bounded caches for tinted SF Symbol space marks and emoji CoreText measurements so
/// hover and 120 Hz swipe frames skip repeated CoreUI lookups and `NSImage.tinted` allocations.
@MainActor
struct ProfileBarMarkCache {
    struct RGBAColor: Hashable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(_ srgb: NSColor) {
            red = srgb.redComponent
            green = srgb.greenComponent
            blue = srgb.blueComponent
            alpha = srgb.alphaComponent
        }
    }

    struct SymbolKey: Hashable {
        let symbol: String
        let accessibilityDescription: String?
        let pointSize: CGFloat
        let weightRaw: CGFloat
        let color: RGBAColor
    }

    struct EmojiSizeKey: Hashable {
        let emoji: String
        let font: NSFont
    }

    private static let limit = 64
    private var symbols: [SymbolKey: NSImage] = [:]
    private var emojiSizes: [EmojiSizeKey: NSSize] = [:]
    var resolveTintedSymbol: @MainActor (String, String?, CGFloat, NSFont.Weight, NSColor) -> NSImage? = ProfileBarMarkCache.makeTintedSymbol
    var measureEmojiSize: @MainActor (String, NSFont) -> NSSize = { emoji, font in
        emoji.size(withAttributes: [.font: font])
    }

    static func makeTintedSymbol(_ name: String, accessibilityDescription: String?, pointSize: CGFloat,
                                 weight: NSFont.Weight, color: NSColor) -> NSImage? {
        NSImage.systemSymbol(name, fallback: nil, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight))?
            .tinted(color)
    }

    mutating func tintedSymbol(_ name: String, accessibilityDescription: String?, pointSize: CGFloat, weight: NSFont.Weight,
                               color: NSColor, appearance: NSAppearance) -> NSImage? {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
        guard let srgb = resolved else {
            return resolveTintedSymbol(name, accessibilityDescription, pointSize, weight, color)
        }
        let key = SymbolKey(symbol: name, accessibilityDescription: accessibilityDescription, pointSize: pointSize,
                            weightRaw: weight.rawValue, color: RGBAColor(srgb))
        if let cached = symbols[key] { return cached }
        guard let image = resolveTintedSymbol(name, accessibilityDescription, pointSize, weight, srgb) else { return nil }
        if symbols.count >= Self.limit { symbols.removeAll(keepingCapacity: true) }
        symbols[key] = image
        return image
    }

    mutating func emojiSize(_ emoji: String, font: NSFont) -> NSSize {
        let key = EmojiSizeKey(emoji: emoji, font: font)
        if let cached = emojiSizes[key] { return cached }
        let measured = measureEmojiSize(emoji, font)
        if emojiSizes.count >= Self.limit { emojiSizes.removeAll(keepingCapacity: true) }
        emojiSizes[key] = measured
        return measured
    }
}
