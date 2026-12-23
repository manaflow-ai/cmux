import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// An equation as the agent page typeset it, sent for an ask or beside the rows it is in (webviews `acpmux/metalRows/md/schema.ts`
/// `MetalMath`, whose names these are). Every length is in thousandths of the size of the text it stands in: x from its left, y
/// down from the baseline. One with no `w` cannot be typeset: its source is what is drawn.
public struct MacPageEquation: Codable, Sendable {
    public var tex: String
    public var block: Bool?
    var w: Double?, up: Double?, down: Double?
    /// The names of the fonts ``Ink/g`` counts.
    var fonts: [String]?
    var ink: [Ink]?
    var tag: Tag?

    struct Tag: Codable, Sendable { var w: Double, ink: [Ink] }

    /// What is in one colour (`c`: none is the text's own): rules `[x, y, w, h, how?]`, outlines and words.
    struct Ink: Codable, Sendable {
        var c: String?
        var r: [[Double]]?
        var p: [Outline]?
        var g: [Words]?
    }

    /// `[x, y, w, h, sx, sy, dx, dy, d]`: what of the path `d`, scaled and then moved, is in the box.
    struct Outline: Codable, Sendable {
        var numbers: [Double], path: String
        init(from decoder: Decoder) throws {
            var list = try decoder.unkeyedContainer()
            numbers = try (0..<8).map { _ in try list.decode(Double.self) }
            path = try list.decode(String.self)
        }

        func encode(to encoder: Encoder) throws {
            var list = encoder.unkeyedContainer()
            for number in numbers { try list.encode(number) }
            try list.encode(path)
        }
    }

    /// `[font, size, y, text, ...x]`: the baseline, and the left of each character.
    struct Words: Codable, Sendable {
        var font: Int, size: Double, y: Double, text: String, x: [Double] = []
        init(from decoder: Decoder) throws {
            var list = try decoder.unkeyedContainer()
            font = try list.decode(Int.self)
            size = try list.decode(Double.self)
            y = try list.decode(Double.self)
            text = try list.decode(String.self)
            while !list.isAtEnd { x.append(try list.decode(Double.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var list = encoder.unkeyedContainer()
            try list.encode(font)
            try list.encode(size)
            try list.encode(y)
            try list.encode(text)
            for at in x { try list.encode(at) }
        }
    }

    public var equation: Equation { Equation(tex, block: block == true) }

    /// The fonts it draws with.
    public var families: [String] { fonts ?? [] }

    /// Its layout, its words in `faces` by their page's names; nil: it cannot be typeset.
    public func layout(_ faces: [String: MacPageFace]) -> EquationLayout? {
        guard let w, let up, let down else { return nil }
        let own = families.map { faces[$0]?.font ?? Self.serif }
        return EquationLayout(width: w / 1000, up: up / 1000, down: down / 1000, ink: Self.ink(ink ?? [], own),
                              tag: tag.map { (width: CGFloat($0.w / 1000), ink: Self.ink($0.ink, own)) })
    }

    /// What the page's own faces fall back to (katex.min.css `font: normal 1.21em KaTeX_Main,Times New Roman,serif`).
    private static var serif: CTFont { CTFontCreateWithName("Times New Roman" as CFString, 1, nil) }

    private static func ink(_ parts: [Ink], _ faces: [CTFont]) -> EquationLayout.Ink {
        var out = EquationLayout.Ink()
        for part in parts {
            let color = part.c.flatMap { Self.color($0) }
            for rule in part.r ?? [] where rule.count >= 4 {
                let how: PlacedRect.Rule = rule.count == 4 ? .solid : rule[4] == 1 ? .dashed : rule[4] == 2 ? .ending : .solid
                out.rules.append(.init(box(rule), how, color: color))
            }
            for outline in part.p ?? [] {
                let at = outline.numbers
                out.outlines.append(.init(box(at), path: outline.path, scale: CGSize(width: at[4] / 1000, height: at[5] / 1000),
                                          origin: CGPoint(x: at[6] / 1000, y: at[7] / 1000), color: color))
            }
            for words in part.g ?? [] where faces.indices.contains(words.font) {
                add(words, faces[words.font], color, to: &out)
            }
        }
        return out
    }

    private static func box(_ at: [Double]) -> CGRect { CGRect(x: at[0] / 1000, y: at[1] / 1000, width: at[2] / 1000, height: at[3] / 1000) }

    /// The glyphs of `words` in `face`, and in another where it has none, as a browser falls back.
    private static func add(_ words: Words, _ face: CTFont, _ color: RGBA?, to out: inout EquationLayout.Ink) {
        var runs: [(font: CTFont, glyphs: [(glyph: CGGlyph, x: CGFloat)])] = []
        for (scalar, x) in zip(words.text.unicodeScalars, words.x) {
            let character = String(scalar), units = Array(character.utf16)
            func drawn(in font: CTFont) -> (font: CTFont, glyph: CGGlyph)? {
                var glyphs = [CGGlyph](repeating: 0, count: units.count)
                return CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) && glyphs[0] != 0 ? (font, glyphs[0]) : nil
            }
            guard let found = drawn(in: face) ?? drawn(in: serif)
                ?? drawn(in: CTFontCreateForString(serif, character as CFString, CFRange(location: 0, length: units.count))) else { continue }
            let place = (glyph: found.glyph, x: CGFloat(x) / 1000)
            if let last = runs.last, last.font === found.font { runs[runs.count - 1].glyphs.append(place) } else { runs.append((found.font, [place])) }
        }
        for run in runs { out.words.append(.init(font: run.font, size: words.size / 1000, y: words.y / 1000, glyphs: run.glyphs, color: color)) }
    }

    /// `#rrggbb` or `#rrggbbaa`.
    private static func color(_ text: String) -> RGBA? {
        let digits = text.dropFirst()
        guard text.hasPrefix("#"), digits.count == 6 || digits.count == 8, let value = UInt32(digits, radix: 16) else { return nil }
        return digits.count == 6 ? RGBA(hex: value) : RGBA(hex: value >> 8, alpha: Float(value & 0xFF) / 255)
    }
}

/// A font of the page's, for the equations that draw with it: WOFF2 in base64.
public struct MacPageFont: Codable, Sendable {
    public var name: String, data: String

    /// The font it is. It is this process's alone, and no other app sees it.
    public var face: MacPageFace? {
        guard let bytes = Data(base64Encoded: data),
              let first = (CTFontManagerCreateFontDescriptorsFromData(bytes as CFData) as? [CTFontDescriptor])?.first else { return nil }
        return MacPageFace(font: CTFontCreateWithFontDescriptor(first, 1, nil))
    }
}

/// A font of the page's, at size 1. Core Text's fonts never change, and any thread may use one.
public struct MacPageFace: Sendable {
    let font: CTFont
}
