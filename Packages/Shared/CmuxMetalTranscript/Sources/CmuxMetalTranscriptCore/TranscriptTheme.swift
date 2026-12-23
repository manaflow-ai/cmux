import CoreGraphics
import CoreText
import Foundation

/// A color as the shader takes it: straight (not premultiplied) sRGB components, 0...1.
public struct RGBA: Equatable, Sendable {
    public var r: Float, g: Float, b: Float, a: Float
    public init(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    public init(hex: UInt32, alpha: Float = 1) {
        self.init(Float((hex >> 16) & 0xFF) / 255, Float((hex >> 8) & 0xFF) / 255, Float(hex & 0xFF) / 255, alpha)
    }

    /// One a page wrote: red, green and blue of 255, and how much of it shows; clear for anything else.
    public init(page: [Double]) {
        self = page.count == 4 ? RGBA(Float(page[0] / 255), Float(page[1] / 255), Float(page[2] / 255), Float(page[3])) : RGBA(0, 0, 0, 0)
    }

    public var cgColor: CGColor { CGColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a)) }
}

/// Every color the transcript draws, by role. Layout stores roles (`ColorRole`), never colors, so an appearance
/// change redraws without laying anything out again.
public enum ColorRole: UInt8, CaseIterable, Sendable {
    case text, secondary, link, codeText, inlineCodeBackground, codeBackground, userCard, toolCard, cardBorder
    case keyword, string, comment, number, type, punctuation
    case diffAddedBackground, diffRemovedBackground, diffAddedText, diffRemovedText, diffHunk
    case statusRunning, statusCompleted, statusFailed, quoteBar, rule, imageFill, selection, scrollIndicator
    case background
}

/// A presenter's colors, indexed by `ColorIndex`. Index 255 is always clear (a stroked rectangle with no fill).
/// `background` is what the renderer clears to.
public struct TranscriptPalette: Sendable {
    public var colors: [RGBA]
    public var background: RGBA
    /// The colours of the rows a page laid out itself (``RowFace``), in the page's own order.
    public var paints: [RGBA] = []
    public static let clear: ColorIndex = 255

    public subscript(role: ColorRole) -> RGBA { colors[Int(role.rawValue)] }
    public subscript(index: ColorIndex) -> RGBA {
        Int(index) < colors.count ? colors[Int(index)] : RGBA(0, 0, 0, 0)
    }

    public init(colors: [RGBA], background: RGBA) {
        self.colors = colors
        self.background = background
    }

    public init(_ table: [ColorRole: RGBA]) {
        colors = ColorRole.allCases.map { table[$0] ?? RGBA(1, 0, 1) }
        background = table[.background] ?? RGBA(1, 1, 1)
    }

    public static let light = TranscriptPalette([
        .background: RGBA(hex: 0xFFFFFF), .text: RGBA(hex: 0x1D1D1F), .secondary: RGBA(hex: 0x6E6E73),
        .link: RGBA(hex: 0x0A64D8), .codeText: RGBA(hex: 0x1D1D1F),
        .inlineCodeBackground: RGBA(hex: 0x000000, alpha: 0.06), .codeBackground: RGBA(hex: 0xF5F5F7),
        .userCard: RGBA(hex: 0xEEF2F8), .toolCard: RGBA(hex: 0xF7F7F9), .cardBorder: RGBA(hex: 0x000000, alpha: 0.08),
        .keyword: RGBA(hex: 0xAD3DA4), .string: RGBA(hex: 0xC41A16), .comment: RGBA(hex: 0x707F8C),
        .number: RGBA(hex: 0x1C00CF), .type: RGBA(hex: 0x3E8087), .punctuation: RGBA(hex: 0x4A4A4F),
        .diffAddedBackground: RGBA(hex: 0x34C759, alpha: 0.14), .diffRemovedBackground: RGBA(hex: 0xFF3B30, alpha: 0.12),
        .diffAddedText: RGBA(hex: 0x1E7A34), .diffRemovedText: RGBA(hex: 0xB3261E), .diffHunk: RGBA(hex: 0x6E6E73),
        .statusRunning: RGBA(hex: 0xFF9F0A), .statusCompleted: RGBA(hex: 0x34C759), .statusFailed: RGBA(hex: 0xFF3B30),
        .quoteBar: RGBA(hex: 0xD1D1D6), .rule: RGBA(hex: 0xE5E5EA), .imageFill: RGBA(hex: 0xE8E8ED),
        .selection: RGBA(hex: 0x0A64D8, alpha: 0.22), .scrollIndicator: RGBA(hex: 0x000000, alpha: 0.32),
    ])

    public static let dark = TranscriptPalette([
        .background: RGBA(hex: 0x1C1C1E), .text: RGBA(hex: 0xF2F2F7), .secondary: RGBA(hex: 0x98989F),
        .link: RGBA(hex: 0x5AA9FF), .codeText: RGBA(hex: 0xE5E5EA),
        .inlineCodeBackground: RGBA(hex: 0xFFFFFF, alpha: 0.10), .codeBackground: RGBA(hex: 0x2A2A2E),
        .userCard: RGBA(hex: 0x2C3442), .toolCard: RGBA(hex: 0x242427), .cardBorder: RGBA(hex: 0xFFFFFF, alpha: 0.08),
        .keyword: RGBA(hex: 0xFF7AB2), .string: RGBA(hex: 0xFF8170), .comment: RGBA(hex: 0x7F8C98),
        .number: RGBA(hex: 0xD9C97C), .type: RGBA(hex: 0x78C2B3), .punctuation: RGBA(hex: 0xB0B0B8),
        .diffAddedBackground: RGBA(hex: 0x30D158, alpha: 0.16), .diffRemovedBackground: RGBA(hex: 0xFF453A, alpha: 0.16),
        .diffAddedText: RGBA(hex: 0x7EE29A), .diffRemovedText: RGBA(hex: 0xFF9089), .diffHunk: RGBA(hex: 0x98989F),
        .statusRunning: RGBA(hex: 0xFFB340), .statusCompleted: RGBA(hex: 0x30D158), .statusFailed: RGBA(hex: 0xFF453A),
        .quoteBar: RGBA(hex: 0x48484A), .rule: RGBA(hex: 0x38383A), .imageFill: RGBA(hex: 0x2C2C2E),
        .selection: RGBA(hex: 0x5AA9FF, alpha: 0.30), .scrollIndicator: RGBA(hex: 0xFFFFFF, alpha: 0.36),
    ])
}

/// Sizes and spacing. One per platform (the phone reads larger), scaled by the host's text size.
public struct TranscriptMetrics: Sendable {
    public var bodySize: CGFloat
    public var codeSize: CGFloat
    public var lineSpacing: CGFloat
    public var horizontalInset: CGFloat
    public var cardPadding: CGFloat
    public var itemGap: CGFloat
    public var blockGap: CGFloat
    public var listIndent: CGFloat
    public var maxContentWidth: CGFloat
    public var toolFoldLines: Int

    public static let mac = TranscriptMetrics(bodySize: 13.5, codeSize: 12, lineSpacing: 1.32, horizontalInset: 20,
                                              cardPadding: 10, itemGap: 14, blockGap: 8, listIndent: 18,
                                              maxContentWidth: 760, toolFoldLines: 12)
    public static let phone = TranscriptMetrics(bodySize: 16, codeSize: 13, lineSpacing: 1.3, horizontalInset: 16,
                                                cardPadding: 10, itemGap: 14, blockGap: 8, listIndent: 18,
                                                maxContentWidth: 10_000, toolFoldLines: 10)
}

/// The fonts layout uses, and a registry giving every CoreText font a small id the glyph atlas keys on. The
/// registry also holds fonts CoreText substituted (emoji, CJK), found on the glyph runs layout reads back.
public final class TranscriptFonts {
    public let body: CTFont
    public let bold: CTFont
    public let italic: CTFont
    public let boldItalic: CTFont
    public let mono: CTFont
    public let monoBold: CTFont
    public let small: CTFont
    public let smallBold: CTFont
    public let headings: [CTFont]
    /// The width of one monospaced character, and an average body character's, for height estimates.
    public let monoAdvance: CGFloat
    public let bodyAdvance: CGFloat

    private let lock = NSLock()
    private var ids: [String: UInt16] = [:]
    private var fonts: [CTFont] = []

    public init(metrics: TranscriptMetrics) {
        let body = CTFontCreateUIFontForLanguage(.system, metrics.bodySize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, metrics.bodySize, nil)
        self.body = body
        bold = Self.trait(body, .traitBold)
        italic = Self.trait(body, .traitItalic)
        boldItalic = Self.trait(body, [.traitBold, .traitItalic])
        let mono = Self.monospaced(size: metrics.codeSize)
        self.mono = mono
        monoBold = Self.trait(mono, .traitBold)
        let small = CTFontCreateCopyWithAttributes(body, metrics.bodySize - 1.5, nil, nil)
        self.small = small
        smallBold = Self.trait(small, .traitBold)
        monoAdvance = Self.advance(of: "0", in: mono)
        bodyAdvance = Self.advance(of: "n", in: body) * 1.08
        headings = [1.55, 1.3, 1.15, 1.05, 1.0, 1.0].map {
            Self.trait(CTFontCreateCopyWithAttributes(body, metrics.bodySize * $0, nil, nil), .traitBold)
        }
    }

    private static func trait(_ font: CTFont, _ traits: CTFontSymbolicTraits) -> CTFont {
        CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) ?? font
    }

    private static func monospaced(size: CGFloat) -> CTFont {
        for name in ["SFMono-Regular", "Menlo-Regular"] {
            let font = CTFontCreateWithName(name as CFString, size, nil)
            if (CTFontCopyPostScriptName(font) as String) == name { return font }
        }
        return CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil) ?? CTFontCreateWithName("Courier" as CFString, size, nil)
    }

    /// The id of `font` (registering it the first time).
    public func id(of font: CTFont) -> UInt16 {
        let key = (CTFontCopyPostScriptName(font) as String) + "@" + String(Double(CTFontGetSize(font)))
        lock.lock()
        defer { lock.unlock() }
        if let id = ids[key] { return id }
        let id = UInt16(fonts.count)
        fonts.append(font)
        ids[key] = id
        return id
    }

    public func font(_ id: UInt16) -> CTFont {
        lock.lock()
        defer { lock.unlock() }
        return fonts[Int(id)]
    }

    private static func advance(of character: Character, in font: CTFont) -> CGFloat {
        var chars = Array(String(character).utf16)
        var glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(font, &chars, &glyph, 1)
        var size = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &size, 1)
        return size.width
    }
}
