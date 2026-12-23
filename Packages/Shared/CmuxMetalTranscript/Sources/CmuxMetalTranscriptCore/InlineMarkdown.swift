import CoreText
import Foundation

/// Attribute keys layout reads back from CoreText's glyph runs.
enum TranscriptAttribute {
    static var role: NSAttributedString.Key { NSAttributedString.Key("cmux.role") }
    static var link: NSAttributedString.Key { NSAttributedString.Key("cmux.link") }
    static var inlineCode: NSAttributedString.Key { NSAttributedString.Key("cmux.inlineCode") }
    /// An ``InlineRoom``, on the character that stands for it.
    static var room: NSAttributedString.Key { NSAttributedString.Key("cmux.room") }
    /// How far over the line the words stand (a footnote's number).
    static var raise: NSAttributedString.Key { NSAttributedString.Key("cmux.raise") }
    /// A line through the words.
    static var struck: NSAttributedString.Key { NSAttributedString.Key("cmux.struck") }
    /// Where a line may end in the words (``DisplayBuilder/Breaks``).
    static var breaks: NSAttributedString.Key { NSAttributedString.Key("cmux.breaks") }
}

/// Builds a block's display string: markers stripped, runs styled (font and palette color), links collected.
public struct DisplayBuilder {
    public let string = NSMutableAttributedString()
    public private(set) var links: [String] = []
    private var length = 0

    public init() {}

    mutating func append(_ text: String, font: CTFont, role: ColorRole, link: Int? = nil, inlineCode: Bool = false) {
        append(text, font: font, color: role.rawValue, link: link, inlineCode: inlineCode)
    }

    public mutating func append(_ text: String, font: CTFont, color: ColorIndex, link: Int? = nil,
                                inlineCode: Bool = false, kern: CGFloat? = nil) {
        guard !text.isEmpty else { return }
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            TranscriptAttribute.role: NSNumber(value: color),
        ]
        if let kern { attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = NSNumber(value: Double(kern)) }
        if let link { attributes[TranscriptAttribute.link] = NSNumber(value: link) }
        if inlineCode { attributes[TranscriptAttribute.inlineCode] = NSNumber(value: true) }
        string.append(NSAttributedString(string: text, attributes: attributes))
        length += (text as NSString).length
    }

    mutating func append(bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, font: CTFont, role: ColorRole,
                         link: Int? = nil, inlineCode: Bool = false) {
        append(bytes: bytes, range, font: font, color: role.rawValue, link: link, inlineCode: inlineCode)
    }

    public mutating func append(bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, font: CTFont, color: ColorIndex,
                                link: Int? = nil, inlineCode: Bool = false) {
        guard !range.isEmpty else { return }
        append(String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self), font: font, color: color,
               link: link, inlineCode: inlineCode)
    }

    /// Where a line may end inside words, by the page's rules (``PageLineBreaks``).
    public enum Breaks: Int, Sendable {
        /// Also at a long word's marks.
        case marks
        /// Only where a line may end in any text (a chip's words).
        case plain
        /// Nowhere (a reference: its icon and its words).
        case never
        /// Nowhere, however narrow the line (an equation).
        case whole
    }

    /// Marks the characters from `start` on: how far they are raised, whether a line runs through them, where they break.
    public mutating func mark(from start: Int, raise: CGFloat = 0, struck: Bool = false, breaks: Breaks = .marks) {
        guard start < length else { return }
        let range = NSRange(location: start, length: length - start)
        if raise != 0 { string.addAttribute(TranscriptAttribute.raise, value: NSNumber(value: Double(raise)), range: range) }
        if struck { string.addAttribute(TranscriptAttribute.struck, value: NSNumber(value: true), range: range) }
        if breaks != .marks { string.addAttribute(TranscriptAttribute.breaks, value: NSNumber(value: breaks.rawValue), range: range) }
    }

    /// Adds room with no character in it.
    public mutating func addRoom(_ room: InlineRoom, font: CTFont, color: ColorIndex, link: Int? = nil, inlineCode: Bool = false) {
        let start = length
        append(InlineRoom.character, font: font, color: color, link: link, inlineCode: inlineCode)
        let range = NSRange(location: start, length: length - start)
        string.addAttribute(TranscriptAttribute.room, value: room, range: range)
        if let delegate = room.delegate {
            string.addAttribute(NSAttributedString.Key(kCTRunDelegateAttributeName as String), value: delegate, range: range)
        }
        hasRooms = true
    }

    /// Adds `text`, no character of which is drawn: `box` stands in its place, one piece of the line it is on. The words stay
    /// what a search and a selection read.
    public mutating func addWhole(_ text: String, as box: InlineRoom.Box, font: CTFont, color: ColorIndex) {
        let start = length
        // A line would end at a newline.
        append(String(String.UnicodeScalarView(text.unicodeScalars.map { CharacterSet.newlines.contains($0) ? " " : $0 })), font: font, color: color)
        guard length > start else { return }
        let first = string.mutableString.rangeOfComposedCharacterSequence(at: start), rest = NSRange(location: NSMaxRange(first), length: length - NSMaxRange(first))
        for (range, room) in [(first, InlineRoom(box)), (rest, InlineRoom(width: 0, keeps: .neither))] where range.length > 0 {
            string.addAttribute(TranscriptAttribute.room, value: room, range: range)
            if let delegate = room.delegate { string.addAttribute(NSAttributedString.Key(kCTRunDelegateAttributeName as String), value: delegate, range: range) }
        }
        mark(from: start, breaks: .whole)
        if box.alone != nil { alone.append((NSRange(location: start, length: length - start), box)) }
        hasRooms = true
    }

    /// The boxes that have a line of their own (``InlineRoom/Box/alone``), in order.
    private(set) var alone: [(range: NSRange, box: InlineRoom.Box)] = []

    /// Whether some of its characters stand for room (``InlineRoom``).
    public private(set) var hasRooms = false

    public mutating func addLink(_ url: String) -> Int {
        links.append(url)
        return links.count - 1
    }

    public var utf16Length: Int { length }

    /// Tab stops every `interval` points (CSS `tab-size`).
    public func setTabs(every interval: CGFloat) {
        guard string.mutableString.range(of: "\t").location != NSNotFound else { return }
        // No stops of its own (CoreText starts with 12 of them, 28 points apart): only the interval.
        var stops = [] as CFArray, interval = interval
        let style = withUnsafePointer(to: &stops) { stops in
            withUnsafePointer(to: &interval) { interval in
                CTParagraphStyleCreate([
                    CTParagraphStyleSetting(spec: .tabStops, valueSize: MemoryLayout<CFArray>.size, value: stops),
                    CTParagraphStyleSetting(spec: .defaultTabInterval, valueSize: MemoryLayout<CGFloat>.size, value: interval),
                ], 2)
            }
        }
        string.addAttribute(NSAttributedString.Key(kCTParagraphStyleAttributeName as String), value: style,
                            range: NSRange(location: 0, length: string.length))
    }
}

/// The fonts and colors inline markdown draws with: one per presenter (the Mac pane's, the phone's).
public struct MarkdownTextStyle {
    public var body: CTFont
    public var bold: CTFont
    public var italic: CTFont
    public var boldItalic: CTFont
    public var code: CTFont
    public var text: ColorIndex
    public var secondary: ColorIndex
    public var link: ColorIndex
    public var codeText: ColorIndex

    public init(body: CTFont, bold: CTFont, italic: CTFont, boldItalic: CTFont, code: CTFont, text: ColorIndex,
                secondary: ColorIndex, link: ColorIndex, codeText: ColorIndex) {
        self.body = body; self.bold = bold; self.italic = italic; self.boldItalic = boldItalic; self.code = code
        self.text = text; self.secondary = secondary; self.link = link; self.codeText = codeText
    }

    init(fonts: TranscriptFonts) {
        self.init(body: fonts.body, bold: fonts.bold, italic: fonts.italic, boldItalic: fonts.boldItalic,
                  code: fonts.mono, text: ColorRole.text.rawValue, secondary: ColorRole.secondary.rawValue,
                  link: ColorRole.link.rawValue, codeText: ColorRole.codeText.rawValue)
    }
}

/// Inline markdown: `code`, **strong**, *emphasis*, ~~strike~~, [text](url), bare http(s) links, backslash escapes.
/// Unclosed markers stay literal, so a streamed `**` does not turn the rest of a paragraph bold and back.
public enum InlineMarkdown {
    struct Style {
        var bold = false
        var italic = false
        var strike = false
    }

    static func append(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, fonts: TranscriptFonts,
                       base: CTFont? = nil, role: ColorRole, into builder: inout DisplayBuilder) {
        append(bytes, range, style: MarkdownTextStyle(fonts: fonts), base: base, color: role.rawValue, into: &builder)
    }

    /// Appends the inline markdown of `bytes[range]` in `style`; `base` replaces the body font (headings, titles),
    /// `color` the text color.
    public static func append(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, style fonts: MarkdownTextStyle,
                              base: CTFont? = nil, color role: ColorIndex, into builder: inout DisplayBuilder) {
        var style = Style()
        // The marker that opened the italic run (`*` or `_`): only the same marker closes it.
        var italicMarker: UInt8?
        var runStart = range.lowerBound
        var i = range.lowerBound
        let end = range.upperBound

        func font(for style: Style) -> CTFont {
            if let base {
                return style.italic ? (CTFontCreateCopyWithSymbolicTraits(base, 0, nil, .traitItalic, .traitItalic) ?? base) : base
            }
            switch (style.bold, style.italic) {
            case (true, true): return fonts.boldItalic
            case (true, false): return fonts.bold
            case (false, true): return fonts.italic
            case (false, false): return fonts.body
            }
        }

        func flush(_ upTo: Int) {
            if upTo > runStart {
                builder.append(bytes: bytes, runStart..<upTo, font: font(for: style), color: style.strike ? fonts.secondary : role)
            }
        }

        func find(_ needle: [UInt8], from: Int) -> Int? {
            guard !needle.isEmpty, from + needle.count <= end else { return nil }
            var j = from
            while j + needle.count <= end {
                if bytes[j] == needle[0] {
                    var match = true
                    for k in 1..<needle.count where bytes[j + k] != needle[k] { match = false; break }
                    if match { return j }
                }
                j += 1
            }
            return nil
        }

        while i < end {
            let c = bytes[i]
            switch c {
            case UInt8(ascii: "\\") where i + 1 < end && isPunctuation(bytes[i + 1]):
                flush(i)
                runStart = i + 1
                i += 2
            case UInt8(ascii: "`"):
                var ticks = 0
                while i + ticks < end, bytes[i + ticks] == UInt8(ascii: "`") { ticks += 1 }
                let fence = [UInt8](repeating: UInt8(ascii: "`"), count: ticks)
                if let close = find(fence, from: i + ticks) {
                    flush(i)
                    var inner = (i + ticks)..<close
                    if inner.count >= 2, bytes[inner.lowerBound] == 32, bytes[inner.upperBound - 1] == 32 {
                        inner = (inner.lowerBound + 1)..<(inner.upperBound - 1)
                    }
                    builder.append(bytes: bytes, inner, font: fonts.code, color: fonts.codeText, inlineCode: true)
                    i = close + ticks
                    runStart = i
                } else {
                    i += ticks
                }
            case UInt8(ascii: "_"),
                 UInt8(ascii: "*") where !(i + 1 < end && bytes[i + 1] == c):
                // A single `*` or `_` is italic on the web pane's word boundaries (markdownModel.ts INLINE_RE): it
                // opens after a non-word character and before a non-space, closes after a non-space and before a
                // non-word character. A run of two or more `_` is text (`__init__`): the pane has no `__` bold.
                if c == UInt8(ascii: "_"), i + 1 < end, bytes[i + 1] == c {
                    while i < end, bytes[i] == c { i += 1 }
                    continue
                }
                let before: UInt8 = i > range.lowerBound ? bytes[i - 1] : 32
                let after: UInt8 = i + 1 < end ? bytes[i + 1] : 32
                func closes(at j: Int) -> Bool {
                    let previous = bytes[j - 1], next: UInt8 = j + 1 < end ? bytes[j + 1] : 32
                    return !isSpace(previous) && !isWordByte(next) && next != c
                }
                if style.italic {
                    guard italicMarker == c, closes(at: i) else { i += 1; continue }
                    flush(i)
                    style.italic = false
                    italicMarker = nil
                } else {
                    let opens = !isWordByte(before) && before != c && !isSpace(after) && after != c
                    var j = i + 2
                    while opens, j < end, !(bytes[j] == c && closes(at: j)) { j += 1 }
                    guard opens, j < end else { i += 1; continue }
                    flush(i)
                    style.italic = true
                    italicMarker = c
                }
                i += 1
                runStart = i
            case UInt8(ascii: "*"), UInt8(ascii: "~"):
                let double = i + 1 < end && bytes[i + 1] == c
                if c == UInt8(ascii: "~") && !double { i += 1; continue }
                let width = double ? 2 : 1
                let marker = [UInt8](repeating: c, count: width)
                let opening: Bool
                if c == UInt8(ascii: "~") { opening = !style.strike } else if double { opening = !style.bold } else { opening = !style.italic }
                if opening {
                    // Open only when it closes later in the block, and not before whitespace.
                    guard i + width < end, bytes[i + width] != 32, find(marker, from: i + width) != nil else {
                        i += width
                        continue
                    }
                }
                flush(i)
                if c == UInt8(ascii: "~") { style.strike.toggle() } else if double { style.bold.toggle() } else { style.italic.toggle() }
                i += width
                runStart = i
            case UInt8(ascii: "["):
                if let close = find([UInt8(ascii: "]"), UInt8(ascii: "(")], from: i + 1),
                   let paren = find([UInt8(ascii: ")")], from: close + 2) {
                    flush(i)
                    let url = String(decoding: UnsafeBufferPointer(rebasing: bytes[(close + 2)..<paren]), as: UTF8.self)
                    if isAllowedLink(url) {
                        let link = builder.addLink(url)
                        builder.append(bytes: bytes, (i + 1)..<close, font: font(for: style), color: fonts.link, link: link)
                    } else {
                        builder.append(bytes: bytes, (i + 1)..<close, font: font(for: style), color: role)
                    }
                    i = paren + 1
                    runStart = i
                } else {
                    i += 1
                }
            case UInt8(ascii: "h") where startsBareLink(bytes, i, end) && (i == range.lowerBound || !isWordByte(bytes[i - 1])):
                flush(i)
                var j = i
                while j < end, bytes[j] != 32, bytes[j] != 10, bytes[j] != 9, bytes[j] != UInt8(ascii: "<") { j += 1 }
                while j > i, isTrailingPunctuation(bytes[j - 1]) { j -= 1 }
                let url = String(decoding: UnsafeBufferPointer(rebasing: bytes[i..<j]), as: UTF8.self)
                let link = builder.addLink(url)
                builder.append(url, font: font(for: style), color: fonts.link, link: link)
                i = j
                runStart = i
            default:
                i += 1
            }
        }
        flush(end)
    }

    /// The link policy: only web and mail links are links (message text is untrusted).
    public static func isAllowedLink(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:")
    }

    private static func startsBareLink(_ bytes: UnsafeBufferPointer<UInt8>, _ i: Int, _ end: Int) -> Bool {
        let https = Array("https://".utf8)
        let http = Array("http://".utf8)
        func has(_ prefix: [UInt8]) -> Bool {
            guard i + prefix.count < end else { return false }
            for k in 0..<prefix.count where bytes[i + k] != prefix[k] { return false }
            return true
        }
        return has(https) || has(http)
    }

    private static func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }

    private static func isWordByte(_ c: UInt8) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c >= 128
    }

    private static func isPunctuation(_ c: UInt8) -> Bool {
        (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126)
    }

    private static func isTrailingPunctuation(_ c: UInt8) -> Bool {
        c == UInt8(ascii: ".") || c == UInt8(ascii: ",") || c == UInt8(ascii: ";") || c == UInt8(ascii: ":")
            || c == UInt8(ascii: "!") || c == UInt8(ascii: "?") || c == UInt8(ascii: ")") || c == UInt8(ascii: "'")
            || c == UInt8(ascii: "\"")
    }
}

/// A small per-line code highlighter: keywords, strings, comments, numbers, types. Byte ranges of one line.
public enum SyntaxHighlighter {
    private static let keywords: Set<String> = [
        "fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "use", "mod", "const", "static", "return", "if",
        "else", "for", "while", "loop", "match", "in", "as", "where", "self", "Self", "func", "var", "class",
        "protocol", "extension", "import", "guard", "switch", "case", "default", "break", "continue", "def", "from",
        "lambda", "async", "await", "yield", "function", "export", "interface", "type", "new", "this", "true",
        "false", "nil", "null", "None", "True", "False", "try", "catch", "throw", "throws", "final", "public",
        "private", "internal", "package", "go", "chan", "defer", "select", "do", "with", "not", "and", "or", "is",
        "u8", "u16", "u32", "u64", "usize", "i32", "i64", "f32", "f64", "bool", "void", "int", "str", "String",
    ]

    /// Token roles over `range` (absolute byte offsets).
    public static func tokens(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, language: CodeLanguage)
        -> [(Range<Int>, ColorRole)] {
        guard language != .plain, language != .other, language != .diff else { return [] }
        var out: [(Range<Int>, ColorRole)] = []
        var i = range.lowerBound
        let end = range.upperBound
        let hashComments = language == .python || language == .shell
        while i < end {
            let c = bytes[i]
            if (c == UInt8(ascii: "/") && i + 1 < end && bytes[i + 1] == UInt8(ascii: "/"))
                || (hashComments && c == UInt8(ascii: "#")) {
                out.append((i..<end, .comment))
                return out
            }
            if c == UInt8(ascii: "\"") || c == UInt8(ascii: "'") || c == UInt8(ascii: "`") {
                var j = i + 1
                while j < end, bytes[j] != c {
                    if bytes[j] == UInt8(ascii: "\\") { j += 1 }
                    j += 1
                }
                let stop = min(j + 1, end)
                out.append((i..<stop, .string))
                i = stop
                continue
            }
            if c >= 48 && c <= 57 {
                var j = i
                while j < end, (bytes[j] >= 48 && bytes[j] <= 57) || bytes[j] == UInt8(ascii: "_")
                    || bytes[j] == UInt8(ascii: ".") || bytes[j] == UInt8(ascii: "x") { j += 1 }
                out.append((i..<j, .number))
                i = j
                continue
            }
            if isIdentStart(c) {
                var j = i
                while j < end, isIdent(bytes[j]) { j += 1 }
                let word = String(decoding: UnsafeBufferPointer(rebasing: bytes[i..<j]), as: UTF8.self)
                if keywords.contains(word) {
                    out.append((i..<j, .keyword))
                } else if c >= 65 && c <= 90 {
                    out.append((i..<j, .type))
                }
                i = j
                continue
            }
            i += 1
        }
        return out
    }

    private static func isIdentStart(_ c: UInt8) -> Bool {
        (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == UInt8(ascii: "_")
    }

    private static func isIdent(_ c: UInt8) -> Bool { isIdentStart(c) || (c >= 48 && c <= 57) }
}
