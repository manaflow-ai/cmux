import CoreGraphics
import CoreText
import Foundation

/// The fonts rows use, each given a small id the glyph atlas keys on. Thread safe: rows lay out off the main
/// thread. (The Metal transcript's `TranscriptFonts.id(of:)`, CmuxMetalTranscript/TranscriptTheme.swift.)
public final class ListFontRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String: UInt16] = [:]
    private var fonts: [CTFont] = []

    /// Draws a font's first glyphs off the main thread the first time a line lays out in it (`ListFontWarmer`); nil
    /// warms nothing.
    public var warmer: ListFontWarmer? = .shared

    public init() {}

    /// The id of `font`, registering it the first time. A font is its PostScript name, size and the variation
    /// axes it carries (a weight made by `CTFontCreateCopyWithAttributes` keeps the family's name).
    public func id(of font: CTFont) -> UInt16 { register(font).id }

    /// `id(of:)`, and whether this call registered the font.
    public func register(_ font: CTFont) -> (id: UInt16, isNew: Bool) {
        var key = (CTFontCopyPostScriptName(font) as String) + "@" + String(Double(CTFontGetSize(font)))
        if let variation = CTFontCopyVariation(font) as? [NSNumber: NSNumber], !variation.isEmpty {
            key += variation.sorted { $0.key.intValue < $1.key.intValue }.map { "|\($0.key)=\($0.value)" }.joined()
        }
        let matrix = CTFontGetMatrix(font)
        if matrix != .identity { key += "|m\(matrix.a),\(matrix.b),\(matrix.c),\(matrix.d)" }
        lock.lock()
        defer { lock.unlock() }
        if let id = ids[key] { return (id, false) }
        let id = UInt16(truncatingIfNeeded: fonts.count)
        fonts.append(font)
        ids[key] = id
        return (id, true)
    }

    public func font(_ id: UInt16) -> CTFont {
        lock.lock()
        defer { lock.unlock() }
        return fonts[Int(id)]
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return fonts.count
    }
}

/// One glyph of a laid-out line: its pen position relative to the line's origin (left edge, baseline; y grows
/// down), the glyph id and the font id.
public struct ListGlyph: Hashable, Sendable {
    /// The pen's x in the line, as CoreText gives it: a Double, so the pixel a glyph lands on is the one
    /// CoreGraphics picks (a Float flips glyphs that sit on a quantization boundary by a whole pixel).
    public var x: Double
    public var y: Float
    public var glyph: UInt16
    public var font: UInt16
}

/// How a line that does not fit ends.
public enum ListTruncation: Hashable, Sendable {
    /// Cut at the width and end with "…" (U+2026) in the font at the cut: AppKit's and UIKit's
    /// `.byTruncatingTail`.
    case tail
    /// "…" at the start (`.byTruncatingHead`).
    case head
    /// "…" in the middle (`.byTruncatingMiddle`).
    case middle
    /// Lay out the whole line; the presenter clips it (`ListDisplayBuilder.clip(_:fadeTrailing:)` fades it out).
    case none
}

/// One line of text laid out by CoreText: the same shaping, kerning, ligatures, font fallback (emoji, CJK) and
/// truncation as the platform's own text, as glyph runs the renderer draws from the glyph atlas.
public struct ListTextLine: Sendable {
    public struct Run: Sendable {
        public var glyphs: [ListGlyph]
        /// The run's colour; nil takes the colour the presenter draws the line with.
        public var color: ListColor?
    }

    public var runs: [Run]
    /// The typographic width after truncation, points.
    public var width: CGFloat
    public var ascent: CGFloat
    public var descent: CGFloat
    public var leading: CGFloat
    public var isTruncated: Bool
    /// The text as laid out (the host's text field shows it for rename, VoiceOver reads it).
    public var string: String

    /// The line's box from its top (baseline - ascent) to its bottom (baseline + descent).
    public var height: CGFloat { ascent + descent }

    /// Lays out `string` in one font and colour.
    public static func make(_ string: String, font: CTFont, color: ListColor? = nil, maxWidth: CGFloat? = nil,
                            truncation: ListTruncation = .tail, kern: CGFloat? = nil,
                            fonts: ListFontRegistry) -> ListTextLine {
        var attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        if let color { attributes[ListTextLine.colorKey] = ListColorBox(color) }
        if let kern { attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = kern }
        return make(NSAttributedString(string: string, attributes: attributes), maxWidth: maxWidth,
                    truncation: truncation, fonts: fonts)
    }

    /// The attribute a run's colour is read from first (a `ListColorBox`); then `kCTForegroundColorAttributeName`
    /// (a CGColor) and the platform's foreground colour (an NSColor or UIColor, through its `CGColor`).
    public static let colorKey = NSAttributedString.Key("CmuxMetalListColor")

    /// Lays out an attributed string (fonts as `kCTFontAttributeName` / NSFont / UIFont, colours as above).
    public static func make(_ attributed: NSAttributedString, maxWidth: CGFloat? = nil,
                            truncation: ListTruncation = .tail, fonts: ListFontRegistry) -> ListTextLine {
        var line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
        var truncated = false
        if let maxWidth, truncation != .none, CTLineGetTypographicBounds(line, nil, nil, nil) > Double(maxWidth) {
            let type: CTLineTruncationType = truncation == .head ? .start : truncation == .middle ? .middle : .end
            let length = attributed.length
            // The token takes the attributes of the text it replaces, as the platform's truncation does.
            let atIndex: Int
            switch truncation {
            case .head: atIndex = 0
            case .middle: atIndex = length / 2
            default:
                let cut = CTLineGetStringIndexForPosition(line, CGPoint(x: maxWidth, y: 0))
                atIndex = min(max(0, cut == kCFNotFound ? length - 1 : cut - 1), max(0, length - 1))
            }
            let tokenAttributes = length > 0 ? attributed.attributes(at: atIndex, effectiveRange: nil) : [:]
            let token = CTLineCreateWithAttributedString(
                NSAttributedString(string: "\u{2026}", attributes: tokenAttributes) as CFAttributedString)
            if let cut = CTLineCreateTruncatedLine(line, Double(max(0, maxWidth)), type, token) {
                line = cut
                truncated = true
            }
        }
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        var runs: [Run] = []
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let fontValue = attributes[kCTFontAttributeName as String] else { continue }
            let font = fontValue as! CTFont // swiftlint:disable:this force_cast (CoreText always gives a CTFont)
            let (fontID, isNewFont) = fonts.register(font)
            var glyphIDs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphIDs)
            // A font met for the first time opens off the main thread, before the atlas rasterizes its glyphs.
            if isNewFont { fonts.warmer?.warm(font, glyphs: glyphIDs) }
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            var glyphs: [ListGlyph] = []
            glyphs.reserveCapacity(count)
            for index in 0..<count {
                glyphs.append(ListGlyph(x: Double(positions[index].x), y: Float(-positions[index].y),
                                        glyph: glyphIDs[index], font: fontID))
            }
            runs.append(Run(glyphs: glyphs, color: runColor(attributes)))
        }
        return ListTextLine(runs: runs, width: width, ascent: ascent, descent: descent, leading: leading,
                            isTruncated: truncated, string: attributed.string)
    }

    private static func runColor(_ attributes: NSDictionary) -> ListColor? {
        if let box = attributes[colorKey.rawValue] as? ListColorBox { return box.color }
        if let value = attributes[kCTForegroundColorAttributeName as String],
           CFGetTypeID(value as CFTypeRef) == CGColor.typeID {
            return ListColor(cgColor: value as! CGColor) // swiftlint:disable:this force_cast (type checked above)
        }
        // NSForegroundColorAttributeName ("NSColor"): an NSColor or a UIColor; both answer `CGColor` by KVC.
        if let object = attributes["NSColor"] as? NSObject, object.responds(to: NSSelectorFromString("CGColor")),
           let cg = object.value(forKey: "CGColor"), CFGetTypeID(cg as CFTypeRef) == CGColor.typeID {
            return ListColor(cgColor: cg as! CGColor) // swiftlint:disable:this force_cast (type checked above)
        }
        return nil
    }
}

/// A `ListColor` as an attribute value.
public final class ListColorBox: NSObject, @unchecked Sendable {
    public let color: ListColor
    public init(_ color: ListColor) { self.color = color }
}
