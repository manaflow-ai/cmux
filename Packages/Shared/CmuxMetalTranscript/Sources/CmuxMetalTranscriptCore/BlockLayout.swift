import CoreGraphics
import CoreText
import Foundation

/// Indices into a presenter's palette (`TranscriptPalette.colors`). `ColorRole` names the default presenter's.
public typealias ColorIndex = UInt8

/// One glyph to draw, relative to its block's top-left, in points. 16 bytes.
public struct PlacedGlyph: Sendable {
    public var x: Float
    /// The baseline.
    public var y: Float
    public var glyph: UInt16
    public var font: UInt16
    public var color: ColorIndex
    /// Its own colour in place of that one, by its number among its block's (``LaidEquations/tints``); 0: none.
    public var tint: UInt8 = 0
    public var pad: UInt16 = 0

    public init(x: Float, y: Float, glyph: UInt16, font: UInt16, color: ColorIndex) {
        self.x = x; self.y = y; self.glyph = glyph; self.font = font; self.color = color
    }
}

/// A filled (and optionally stroked) rounded rectangle, relative to its block's top-left: backgrounds, bubbles,
/// borders, bars, rules, dots.
public struct PlacedRect: Sendable {
    public var rect: CGRect
    public var color: ColorIndex
    public var radius: Float
    /// Which corners are round: 1 top-left, 2 top-right, 4 bottom-right, 8 bottom-left.
    public var corners: UInt8
    /// The lower left corner's own radius (0: it is as the others).
    public var foot: Float = 0
    /// A border inside the rectangle's edge (0: none). The fill may be clear (`TranscriptPalette.clear`).
    public var strokeWidth: Float
    public var strokeColor: ColorIndex
    /// Whether it fades out with the edge of its line's sideways box, though it does not scroll (an edit's line tint).
    public var fades = false
    /// Drawn only while that link, control or word is under the pointer, or only while it is not (a link's underline).
    public var pointed: (on: PointerTarget, shows: Bool)?
    /// A line or a fill of an equation, on whole pixels: as long as its two rounded ends are apart, as thick as rounded down, one
    /// at least, from its top or left; `ending`: from its bottom or right (a box's lower and right border). It scrolls with its words.
    public enum Rule: Sendable { case solid, dashed, ending }
    public var rule: Rule?
    /// As ``PlacedGlyph/tint``.
    public var tint: UInt8 = 0

    public init(rect: CGRect, color: ColorIndex, radius: Float = 0, corners: UInt8 = 15, strokeWidth: Float = 0,
                strokeColor: ColorIndex = 0) {
        self.rect = rect; self.color = color; self.radius = radius; self.corners = corners
        self.strokeWidth = strokeWidth; self.strokeColor = strokeColor
    }

    init(rect: CGRect, role: ColorRole, radius: Float, corners: UInt8) {
        self.init(rect: rect, color: role.rawValue, radius: radius, corners: corners)
    }
}

/// What the pointer can be on in a block: one of its controls, one of its links (``LaidBlock/links``).
public enum PointerTarget: Sendable, Equatable {
    case control(Int), link(Int)
    /// Or words that do nothing of their own, though a card says more of them (``TranscriptItem/facts``). They may be on a control.
    case words(Int)
}

/// A one-color icon (an SF Symbol by name, or any name the host's icon source knows), tinted. `revealsOnHover`: drawn
/// only while the pointer is over its card (a web pane's button shown on its block's `:hover`).
public struct PlacedIcon: Sendable {
    public var rect: CGRect
    public var name: String
    public var color: ColorIndex
    public var revealsOnHover: Bool
    /// How much of one that reveals on hover shows without the pointer.
    public var rests: Float = 0
    /// Drawn only while the pointer brings its row out (``TranscriptPresenter/revealed(by:in:)``).
    public var isOffered = false
    /// At half its ink: a button that cannot be pressed now.
    public var isDim = false
    /// The path it is, when it is one of its own: a part of an equation, which scrolls with its words.
    public var outline: IconOutline?
    /// As ``PlacedGlyph/tint``.
    public var tint: UInt8 = 0
    public init(rect: CGRect, name: String, color: ColorIndex, revealsOnHover: Bool = false) {
        self.rect = rect; self.name = name; self.color = color; self.revealsOnHover = revealsOnHover
    }
    public init(rect: CGRect, outline: IconOutline, color: ColorIndex) {
        self.init(rect: rect, name: outline.name, color: color)
        self.outline = outline
    }
}

/// A laid-out line: where it sits, and its CoreText line for hit testing and selection.
public struct LaidLine {
    public var origin: CGPoint
    public var ascent: CGFloat
    public var descent: CGFloat
    public var top: CGFloat
    public var bottom: CGFloat
    public var line: CTLine
    public var range: NSRange

    public init(origin: CGPoint, ascent: CGFloat, descent: CGFloat, top: CGFloat, bottom: CGFloat, line: CTLine,
                range: NSRange) {
        self.origin = origin; self.ascent = ascent; self.descent = descent; self.top = top; self.bottom = bottom
        self.line = line; self.range = range
    }
}

/// Lays out one block with CoreText at a width: line breaks (CTTypesetter), glyph runs with the fonts CoreText
/// picked (fallbacks for emoji and other scripts included), bidi, and the block's decoration rectangles.
public struct BlockLayoutContext {
    public var width: CGFloat
    public var metrics: TranscriptMetrics
    public var fonts: TranscriptFonts
    /// The item before the block's item (per block; nil for the first). An item appended later never changes it.
    public var previous: (role: TranscriptItem.Role, kind: TranscriptItem.Kind)?
    /// A user item's whole text when it is short (a bubble's width spans its blocks); nil otherwise.
    public var itemText: [UInt8]?
    /// Its leaves, when it has some.
    public var itemLeaves: [RichLeaf]?
    /// The block's item's whole text length in bytes. A tool header is laid out without the output (snapshot), so
    /// a presenter reads this to know whether the call has output to open.
    public var itemLength = 0
    /// The code card the block is a line of (layout only: an estimate goes by the block alone).
    public var fence: CodeFence?
    /// The colours of a line of code or of a patch, when the host read them.
    public var ink: ArraySlice<CodeInk.Run>?
    /// How wide the widest line of an output's sideways box runs, for its last line (``TranscriptPresenter/keepsLane(_:)``).
    public var runWidth: CGFloat = 0
    /// The block is a line of an output taller than its box (``ScrollBoxRule``), whose scrollbar takes room beside it.
    public var boxed = false
    /// How tall the page is (CSS `100vh`), which some boxes are a part of; 0: not known.
    public var pageHeight: CGFloat = 0
    /// How large the pictures loaded so far are, by their source (``TranscriptDocument/setPicture(_:size:)``).
    public var pictures: [String: CGSize] = [:]
    /// The equations typeset so far (``TranscriptDocument/setEquations(_:)``).
    public var equations: [Equation: EquationLayout] = [:]
    /// The time the block is laid out at (ms since 1970, the document's ``TranscriptDocument/clock``): words that
    /// read the time (a message's age) read this one.
    public var now: Double = 0

    public init(width: CGFloat, metrics: TranscriptMetrics, fonts: TranscriptFonts) {
        self.width = width; self.metrics = metrics; self.fonts = fonts
    }

    /// The column text sits in: centered under `maxContentWidth`, inset on both sides.
    public var contentLeft: CGFloat {
        let column = min(width - 2 * metrics.horizontalInset, metrics.maxContentWidth)
        return max(metrics.horizontalInset, (width - column) / 2)
    }

    public var contentWidth: CGFloat { max(40, min(width - 2 * metrics.horizontalInset, metrics.maxContentWidth)) }
}

enum BlockLayout {
    static func layoutDefault(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> LaidBlock {
        item.text.withUnsafeBufferPointer { bytes in
            layout(block, item: item, bytes: bytes, context: context)
        }
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private static func layout(_ block: Block, item: TranscriptItem, bytes: UnsafeBufferPointer<UInt8>,
                               context: BlockLayoutContext) -> LaidBlock {
        let metrics = context.metrics
        let fonts = context.fonts
        let range = Int(block.start)..<min(Int(block.end), bytes.count)
        let first = block.flags.contains(.firstInItem)
        let last = block.flags.contains(.lastInItem)
        let carded = item.role == .user || item.kind == .tool || item.kind == .diff
        let cardRole: ColorRole = item.role == .user ? .userCard : .toolCard
        let pad = carded ? metrics.cardPadding : 0

        var top: CGFloat = first ? metrics.itemGap : 0
        var left = context.contentLeft + pad
        var textWidth = context.contentWidth - 2 * pad
        var bottomPad: CGFloat = 0
        var rects: [PlacedRect] = []
        var builder = DisplayBuilder()
        var extraGlyphs: [(String, CTFont, ColorRole, CGFloat)] = []
        var lineBackgrounds: ColorRole?
        var wrap = true
        var imageFrame: CGRect?
        let baseRole: ColorRole = item.kind == .thought ? .secondary : .text

        if carded && first { top += pad }
        if carded && last { bottomPad += pad }

        switch block.kind {
        case .paragraph where block.flags.contains(.literal):
            builder.append(bytes: bytes, range, font: fonts.body, role: baseRole)
            bottomPad += last ? 0 : metrics.blockGap
        case .paragraph:
            InlineMarkdown.append(bytes, range, fonts: fonts, base: item.kind == .thought ? fonts.italic : nil,
                                  role: baseRole, into: &builder)
            bottomPad += last ? 0 : metrics.blockGap
        case .heading:
            var start = range.lowerBound
            while start < range.upperBound, bytes[start] == 32 || bytes[start] == UInt8(ascii: "#") { start += 1 }
            let level = max(1, min(6, Int(block.meta)))
            if !first { top += metrics.blockGap * 0.75 }
            InlineMarkdown.append(bytes, start..<range.upperBound, fonts: fonts, base: fonts.headings[level - 1],
                                  role: baseRole, into: &builder)
            bottomPad += metrics.blockGap * 0.75
        case .listItem:
            var start = range.lowerBound
            while start < range.upperBound, bytes[start] == 32 || bytes[start] == 9 { start += 1 }
            var markerEnd = start
            while markerEnd < range.upperBound, bytes[markerEnd] != 32 { markerEnd += 1 }
            let marker = block.flags.contains(.ordered)
                ? String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<markerEnd]), as: UTF8.self)
                : (block.meta % 2 == 0 ? "•" : "◦")
            let depth = CGFloat(block.meta)
            left += metrics.listIndent * (depth + 1)
            textWidth -= metrics.listIndent * (depth + 1)
            extraGlyphs.append((marker, fonts.body, .secondary, left - metrics.listIndent + 2))
            InlineMarkdown.append(bytes, min(markerEnd + 1, range.upperBound)..<range.upperBound, fonts: fonts,
                                  role: baseRole, into: &builder)
            bottomPad += last ? 0 : metrics.blockGap * 0.4
        case .quote:
            var lineStart = range.lowerBound
            var firstLine = true
            while lineStart < range.upperBound {
                var lineEnd = lineStart
                while lineEnd < range.upperBound, bytes[lineEnd] != 10 { lineEnd += 1 }
                var start = lineStart
                while start < lineEnd, bytes[start] == 32 { start += 1 }
                if start < lineEnd, bytes[start] == UInt8(ascii: ">") { start += 1 }
                if start < lineEnd, bytes[start] == 32 { start += 1 }
                if !firstLine { builder.append("\n", font: fonts.body, role: .secondary) }
                InlineMarkdown.append(bytes, start..<lineEnd, fonts: fonts, role: .secondary, into: &builder)
                firstLine = false
                lineStart = lineEnd + 1
            }
            left += 14
            textWidth -= 14
            bottomPad += last ? 0 : metrics.blockGap
        case .table:
            appendTable(bytes, range, fonts: fonts, into: &builder)
            wrap = false
            bottomPad += last ? 0 : metrics.blockGap
        case .rule:
            builder.append(" ", font: fonts.body, role: .text)
            bottomPad += metrics.blockGap
        case .codeLine:
            appendCode(bytes, range, language: CodeLanguage(rawValue: block.meta) ?? .plain, font: fonts.mono,
                       role: .codeText, into: &builder)
            left += 10
            textWidth -= 20
            if block.flags.contains(.firstInGroup) { top += 8 }
            if block.flags.contains(.lastInGroup) { bottomPad += 8 + (last ? 0 : metrics.blockGap) }
        case .toolHeader:
            let title = item.kind == .diff ? (item.title.isEmpty ? "Edit" : item.title) : item.title
            let titleBytes = Array(title.utf8)
            titleBytes.withUnsafeBufferPointer { buffer in
                InlineMarkdown.append(buffer, 0..<buffer.count, fonts: fonts, base: fonts.smallBold, role: .text,
                                      into: &builder)
            }
            left += 16
            textWidth -= 16
            bottomPad += 4
        case .toolLine, .diffLine:
            var role: ColorRole = .codeText
            if block.kind == .diffLine, range.lowerBound < range.upperBound {
                switch bytes[range.lowerBound] {
                case UInt8(ascii: "+"):
                    if !(range.count >= 3 && bytes[range.lowerBound + 1] == UInt8(ascii: "+")) {
                        lineBackgrounds = .diffAddedBackground; role = .diffAddedText
                    }
                case UInt8(ascii: "-"):
                    if !(range.count >= 3 && bytes[range.lowerBound + 1] == UInt8(ascii: "-")) {
                        lineBackgrounds = .diffRemovedBackground; role = .diffRemovedText
                    }
                case UInt8(ascii: "@"): role = .diffHunk
                default: break
                }
            }
            appendCode(bytes, range, language: block.kind == .diffLine ? .rust : .plain, font: fonts.mono, role: role,
                       into: &builder)
        case .toolMore:
            builder.append("… \(block.extra) more lines", font: fonts.small, role: .secondary)
        case .image:
            let size = item.imageSize
            let maxWidth = min(textWidth, 480)
            let scale = size.width > 0 ? min(1, maxWidth / size.width) : 1
            let frame = CGRect(x: left, y: top, width: max(40, size.width * scale), height: max(40, size.height * scale))
            imageFrame = frame
            rects.append(PlacedRect(rect: frame, role: .imageFill, radius: 8, corners: 15))
            let label = "\(String(decoding: item.text, as: UTF8.self))  \(Int(size.width))×\(Int(size.height))"
            builder.append(label, font: fonts.small, role: .secondary)
        }

        // Break lines.
        let attributed = paddingInlineCode(builder.string, pad: InlineCodeStyle(background: 0).padX) as CFAttributedString
        var lines: [LaidLine] = []
        var glyphs: [PlacedGlyph] = []
        var cursorY = top
        let length = CFAttributedStringGetLength(attributed)
        let lineHeightFactor = metrics.lineSpacing
        if length > 0 {
            let typesetter = CTTypesetterCreateWithAttributedString(attributed)
            var start = 0
            while start < length {
                let count = wrap ? CTTypesetterSuggestLineBreak(typesetter, start, Double(max(20, textWidth)))
                    : forcedBreak(builder.string.string as NSString, from: start)
                let lineRange = CFRange(location: start, length: max(1, count))
                let line = CTTypesetterCreateLine(typesetter, lineRange)
                var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                let natural = ascent + descent
                let height = ceil(natural * lineHeightFactor)
                let lineTop = cursorY
                let baseline = lineTop + (height - natural) / 2 + ascent
                var originX = left
                if block.kind == .image, let frame = imageFrame {
                    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
                    originX = frame.midX - width / 2
                }
                let laid = LaidLine(origin: CGPoint(x: originX, y: baseline), ascent: ascent, descent: descent,
                                    top: lineTop, bottom: lineTop + height, line: line,
                                    range: NSRange(location: start, length: max(1, count)))
                if block.kind != .image { lines.append(laid) }
                appendGlyphs(of: line, origin: laid.origin, fonts: fonts, into: &glyphs, rects: &rects,
                             lineTop: lineTop, lineHeight: height)
                if block.kind == .image, let frame = imageFrame {
                    // Center the label in the image placeholder.
                    let shift = frame.midY - (lineTop + height / 2)
                    for index in glyphs.indices { glyphs[index].y += Float(shift) }
                    lines.append(LaidLine(origin: CGPoint(x: originX, y: baseline + shift), ascent: ascent,
                                          descent: descent, top: lineTop + shift, bottom: lineTop + shift + height,
                                          line: line, range: laid.range))
                }
                cursorY += height
                start += max(1, count)
            }
        }
        if block.kind == .image, let frame = imageFrame { cursorY = frame.maxY }
        if block.kind == .rule {
            rects.append(PlacedRect(rect: CGRect(x: left, y: top + (cursorY - top) / 2, width: textWidth, height: 1),
                                    role: .rule, radius: 0, corners: 0))
        }
        for (text, font, role, x) in extraGlyphs {
            let marker = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                TranscriptAttribute.role: NSNumber(value: role.rawValue),
            ]) as CFAttributedString)
            let baseline = lines.first?.origin.y ?? (top + CTFontGetAscent(font))
            var unusedRects: [PlacedRect] = []
            appendGlyphs(of: marker, origin: CGPoint(x: x, y: baseline), fonts: fonts, into: &glyphs, rects: &unusedRects,
                         lineTop: 0, lineHeight: 0)
        }
        let height = ceil(cursorY + bottomPad)

        // Decorations behind the text.
        var background: [PlacedRect] = []
        let columnLeft = context.contentLeft
        let columnWidth = context.contentWidth
        if carded {
            var corners: UInt8 = 0
            if first { corners |= 3 }
            if last { corners |= 12 }
            let cardTop = first ? metrics.itemGap : 0
            background.append(PlacedRect(rect: CGRect(x: columnLeft, y: cardTop, width: columnWidth, height: height - cardTop),
                                         role: cardRole, radius: 10, corners: corners))
        }
        switch block.kind {
        case .codeLine:
            var corners: UInt8 = 0
            let isFirst = block.flags.contains(.firstInGroup)
            let isLast = block.flags.contains(.lastInGroup)
            if isFirst { corners |= 3 }
            if isLast { corners |= 12 }
            let y0 = isFirst ? top - 8 : 0
            let y1 = isLast ? height - (bottomPad - 8) : height
            background.append(PlacedRect(rect: CGRect(x: left - 10, y: y0, width: textWidth + 20, height: y1 - y0),
                                         role: .codeBackground, radius: 8, corners: corners))
        case .quote:
            background.append(PlacedRect(rect: CGRect(x: left - 14, y: top, width: 3, height: cursorY - top),
                                         role: .quoteBar, radius: 1.5, corners: 15))
        case .toolHeader:
            let statusRole: ColorRole
            switch item.status {
            case .failed: statusRole = .statusFailed
            case .running: statusRole = .statusRunning
            case .completed, .none: statusRole = .statusCompleted
            }
            let lineMid = lines.first.map { ($0.top + $0.bottom) / 2 } ?? (top + 8)
            background.append(PlacedRect(rect: CGRect(x: left - 14, y: lineMid - 4, width: 8, height: 8),
                                         role: statusRole, radius: 4, corners: 15))
        default:
            break
        }
        if let lineBackgrounds {
            background.append(PlacedRect(rect: CGRect(x: columnLeft + pad - 4, y: 0, width: columnWidth - 2 * pad + 8, height: height),
                                         role: lineBackgrounds, radius: 0, corners: 0))
        }

        var linkRanges: [(NSRange, Int)] = []
        if !builder.links.isEmpty {
            builder.string.enumerateAttribute(TranscriptAttribute.link, in: NSRange(location: 0, length: length)) { value, range, _ in
                if let number = value as? NSNumber { linkRanges.append((range, number.intValue)) }
            }
        }

        return LaidBlock(height: height, glyphs: glyphs, rects: background + rects, lines: lines,
                         text: builder.string.string, links: builder.links, linkRanges: linkRanges, imageFrame: imageFrame)
    }

    static func forcedBreak(_ string: NSString, from start: Int) -> Int {
        let found = string.rangeOfCharacter(from: .newlines, options: [], range: NSRange(location: start, length: string.length - start))
        if found.location == NSNotFound { return string.length - start }
        return found.location - start + 1
    }

    static func appendGlyphs(of line: CTLine, origin: CGPoint, fonts: TranscriptFonts,
                             into glyphs: inout [PlacedGlyph], rects: inout [PlacedRect],
                             lineTop: CGFloat, lineHeight: CGFloat,
                             inlineCode: InlineCodeStyle? = InlineCodeStyle(background: ColorRole.inlineCodeBackground.rawValue),
                             wholePixels: Bool = false) {
        let runs = (CTLineGetGlyphRuns(line) as? [CTRun]) ?? []
        // `cut`: the corners at the ends a line cut (square, with no room beside the letters: `box-decoration-break: slice`).
        var codeSpans: [(start: Int, end: Int, font: CTFont, minX: CGFloat, maxX: CGFloat, corners: UInt8)] = []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let font = runFont(attributes) else { continue }
            let fontID = fonts.id(of: font)
            let color: ColorIndex = (attributes[TranscriptAttribute.role.rawValue] as? NSNumber)?.uint8Value ?? 0
            var runGlyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &runGlyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            let raise = (attributes[TranscriptAttribute.raise.rawValue] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
            // A character that stands for room draws nothing (its icon: ``icons(of:origin:)``).
            if attributes[TranscriptAttribute.room.rawValue] == nil {
                for index in 0..<count {
                    glyphs.append(PlacedGlyph(x: Float(origin.x + positions[index].x), y: Float(origin.y - raise - positions[index].y),
                                              glyph: runGlyphs[index], font: fontID, color: color))
                }
            }
            if lineHeight > 0, inlineCode != nil, attributes[TranscriptAttribute.inlineCode.rawValue] != nil {
                let range = CTRunGetStringRange(run)
                var advances = [CGSize](repeating: .zero, count: count)
                CTRunGetAdvances(run, CFRange(location: 0, length: count), &advances)
                let minX = positions[0].x, maxX = positions[count - 1].x + advances[count - 1].width
                let keeps = inlineCode?.led == true ? (attributes[TranscriptAttribute.room.rawValue] as? InlineRoom)?.keeps : nil
                if let last = codeSpans.last, last.end == range.location, keeps != .next {
                    codeSpans[codeSpans.count - 1].end = range.location + range.length
                    codeSpans[codeSpans.count - 1].maxX = max(last.maxX, maxX)
                    if keeps == .last { codeSpans[codeSpans.count - 1].corners |= 6 }
                } else {
                    let corners: UInt8 = inlineCode?.led == true ? (keeps == .next ? 9 : 0) : 15
                    codeSpans.append((range.location, range.location + range.length, font, minX, maxX, corners))
                }
            }
        }
        // One chip per code span on the line, from its glyphs: the layout gave the span its padding as kern
        // (``paddingInlineCode``), so the chip spans the text plus that room, between the neighbours. Not from string
        // offsets: CoreText puts an index's caret halfway into the kern before it, which drew the chip half a pad left.
        guard let inlineCode, !codeSpans.isEmpty else { return }
        let lineStart = CTLineGetStringRange(line).location
        // A space a line ends at hangs past its edge: no fill under it.
        let inked = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) - CGFloat(CTLineGetTrailingWhitespaceWidth(line))
        for span in codeSpans {
            let startX = span.minX, endX = inlineCode.led ? min(span.maxX, inked) : span.maxX
            // A span that starts on an earlier line has no room before it here (CSS `box-decoration-break: slice`).
            let left = startX - (span.start > lineStart && !inlineCode.led ? inlineCode.padX : 0)
            // A page's inline box is as tall as its font's whole-pixel ascent and descent.
            let round = { (side: CGFloat) in wholePixels ? side.rounded() : side }
            let ascent = round(CTFontGetAscent(span.font)), descent = round(CTFontGetDescent(span.font))
            rects.append(PlacedRect(rect: CGRect(x: origin.x + left, y: origin.y - ascent - inlineCode.padY,
                                                 width: endX - left, height: ascent + descent + 2 * inlineCode.padY),
                                    color: inlineCode.background, radius: Float(inlineCode.radius), corners: span.corners))
        }
    }

    /// The icons among a line's words, each in the room its character stands for.
    static func icons(of line: CTLine, origin: CGPoint) -> [PlacedIcon] {
        ((CTLineGetGlyphRuns(line) as? [CTRun]) ?? []).compactMap { run in
            guard let room = (CTRunGetAttributes(run) as NSDictionary)[TranscriptAttribute.room.rawValue] as? InlineRoom,
                  let icon = room.icon else { return nil }
            var at = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &at)
            return PlacedIcon(rect: CGRect(x: origin.x + at.x, y: origin.y + icon.drop - icon.side, width: icon.side, height: icon.side),
                              name: icon.name, color: icon.color)
        }
    }

    /// The boxes among a line's words, in a block whose own font is `font`.
    static func boxes(of line: LaidLine, font: CTFont) -> [(index: Int, rect: CGRect)] {
        ((CTLineGetGlyphRuns(line.line) as? [CTRun]) ?? []).compactMap { run in
            guard let room = (CTRunGetAttributes(run) as NSDictionary)[TranscriptAttribute.room.rawValue] as? InlineRoom,
                  let box = room.box else { return nil }
            var at = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &at)
            let top = box.up.map { line.origin.y - $0 } ?? (box.hangs ? line.top + box.margin.height : line.origin.y - PageLineBox.lift(font) - box.size.height / 2)
            return (index: CTRunGetStringRange(run).location, rect: CGRect(x: line.origin.x + at.x + box.margin.width, y: top, width: box.size.width, height: box.size.height))
        }
    }

    /// Room for inline code's padding, as CSS padding takes room: the character before a code span and the span's
    /// last character each get `pad` more advance (`kCTKern`), so the chip's fill sits between its neighbours rather
    /// than over the spaces beside it (verifier on bc01a06: Metal drew "Step[on]more" where React has room).
    static func paddingInlineCode(_ string: NSAttributedString, pad: CGFloat) -> NSAttributedString {
        guard pad > 0 else { return string }
        var spans: [NSRange] = []
        string.enumerateAttribute(TranscriptAttribute.inlineCode, in: NSRange(location: 0, length: string.length)) { value, range, _ in
            if value != nil { spans.append(range) }
        }
        guard !spans.isEmpty else { return string }
        let padded = NSMutableAttributedString(attributedString: string)
        let kern = NSAttributedString.Key(kCTKernAttributeName as String)
        func widen(_ index: Int) {
            let current = (padded.attribute(kern, at: index, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
            padded.addAttribute(kern, value: NSNumber(value: current + Double(pad)), range: NSRange(location: index, length: 1))
        }
        for span in spans {
            if span.location > 0 { widen(span.location - 1) }
            widen(span.location + span.length - 1)
        }
        return padded
    }

    static func appendCode(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, language: CodeLanguage,
                                   font: CTFont, role: ColorRole, into builder: inout DisplayBuilder) {
        guard !range.isEmpty else {
            builder.append(" ", font: font, role: role)
            return
        }
        var ascii = true
        for i in range where bytes[i] >= 128 || bytes[i] == 9 { ascii = false; break }
        let tokens = ascii ? SyntaxHighlighter.tokens(bytes, range, language: language) : []
        guard ascii, !tokens.isEmpty else {
            let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
                .replacingOccurrences(of: "\t", with: "    ")
            builder.append(text, font: font, role: role)
            return
        }
        var cursor = range.lowerBound
        for (tokenRange, tokenRole) in tokens {
            if tokenRange.lowerBound > cursor { builder.append(bytes: bytes, cursor..<tokenRange.lowerBound, font: font, role: role) }
            builder.append(bytes: bytes, tokenRange, font: font, role: role == .codeText ? tokenRole : role)
            cursor = tokenRange.upperBound
        }
        if cursor < range.upperBound { builder.append(bytes: bytes, cursor..<range.upperBound, font: font, role: role) }
    }

    static func appendTable(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, fonts: TranscriptFonts,
                                    into builder: inout DisplayBuilder) {
        var rows: [[String]] = []
        var lineStart = range.lowerBound
        while lineStart < range.upperBound {
            var lineEnd = lineStart
            while lineEnd < range.upperBound, bytes[lineEnd] != 10 { lineEnd += 1 }
            let line = String(decoding: UnsafeBufferPointer(rebasing: bytes[lineStart..<lineEnd]), as: UTF8.self)
            var cells = line.split(separator: "|", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if cells.first == "" { cells.removeFirst() }
            if cells.last == "" { cells.removeLast() }
            let isSeparator = !cells.isEmpty && cells.allSatisfy { cell in
                !cell.isEmpty && cell.allSatisfy { $0 == "-" || $0 == ":" }
            }
            if !isSeparator { rows.append(cells) }
            lineStart = lineEnd + 1
        }
        let columns = rows.map(\.count).max() ?? 0
        var widths = [Int](repeating: 0, count: columns)
        for row in rows { for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) } }
        for (rowIndex, row) in rows.enumerated() {
            if rowIndex > 0 { builder.append("\n", font: fonts.mono, role: .text) }
            var text = ""
            for column in 0..<columns {
                let cell = column < row.count ? row[column] : ""
                text += cell + String(repeating: " ", count: widths[column] - cell.count + (column + 1 < columns ? 3 : 0))
            }
            builder.append(text, font: rowIndex == 0 ? fonts.monoBold : fonts.mono, role: rowIndex == 0 ? .text : .codeText)
        }
    }

    /// The default look's height estimate, from a block's byte count and line count.
    static func estimateDefault(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double {
        let metrics = context.metrics
        func lineHeight(_ font: CTFont) -> Double {
            Double(ceil((CTFontGetAscent(font) + CTFontGetDescent(font)) * metrics.lineSpacing))
        }
        let lineHeights = (body: lineHeight(context.fonts.body), mono: lineHeight(context.fonts.mono),
                           small: lineHeight(context.fonts.small))
        let carded = item.role == .user || item.kind == .tool || item.kind == .diff
        let pad = carded ? Double(metrics.cardPadding) : 0
        var height = 0.0
        if block.flags.contains(.firstInItem) { height += Double(metrics.itemGap) + (carded ? pad : 0) }
        if block.flags.contains(.lastInItem), carded { height += pad }
        let width = Double(context.contentWidth) - 2 * pad
        let bytes = Int(block.end) - Int(block.start)
        switch block.kind {
        case .codeLine, .toolLine, .diffLine:
            let columns = max(1, Int((width - 20) / Double(context.fonts.monoAdvance)))
            height += Double(max(1, (bytes + columns - 1) / columns)) * lineHeights.mono
            if block.kind == .codeLine {
                if block.flags.contains(.firstInGroup) { height += 8 }
                if block.flags.contains(.lastInGroup) { height += 8 + (block.flags.contains(.lastInItem) ? 0 : Double(metrics.blockGap)) }
            }
        case .toolHeader:
            height += lineHeights.small + 4
        case .toolMore:
            height += lineHeights.small
        case .image:
            let size = item.imageSize
            let maxWidth = min(width, 480)
            let scale = size.width > 0 ? min(1, maxWidth / Double(size.width)) : 1
            height += max(40, Double(size.height) * scale)
        case .rule:
            height += lineHeights.body + Double(metrics.blockGap)
        case .table:
            height += Double(max(1, TextLayoutEngine.newlines(in: block, item: item) + 1)) * lineHeights.mono + Double(metrics.blockGap)
        case .heading:
            height += lineHeights.body * 1.4 + Double(metrics.blockGap) * 1.5
        case .paragraph, .listItem, .quote:
            let columns = max(1, Int(width / Double(context.fonts.bodyAdvance)))
            let lines = max(1, (bytes + columns - 1) / columns) + TextLayoutEngine.newlines(in: block, item: item)
            height += Double(lines) * lineHeights.body + Double(metrics.blockGap)
        }
        return ceil(height)
    }
}

/// The font CoreText chose for a run (fallbacks included). Checked by Core Foundation type rather than cast: a
/// run always carries one, and a run without one is skipped instead of crashing the frame.
func runFont(_ attributes: NSDictionary) -> CTFont? {
    guard let value = attributes[kCTFontAttributeName as String] else { return nil }
    let object = value as CFTypeRef
    guard CFGetTypeID(object) == CTFontGetTypeID() else { return nil }
    return unsafeBitCast(object, to: CTFont.self)
}
