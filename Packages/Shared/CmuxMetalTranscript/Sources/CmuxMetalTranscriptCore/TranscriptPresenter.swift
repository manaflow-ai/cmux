import CoreGraphics
import CoreText
import Foundation

/// How a transcript looks: one per platform. The renderer, the document, virtualization, anchoring, selection and
/// accessibility are shared; a presenter decides every pixel of a block (fonts, sizes, spacing, colors, shapes).
///
/// The Mac's presenter reproduces the React agent pane exactly (Metal there is a rendering swap only); the phone's
/// reproduces its own compact UIKit chat. The two designs stay separate (Aziz, 2026-12-19: "Do not unify the two
/// designs; share only the renderer"). `DefaultTranscriptPresenter` is a neutral fallback for tests and benches.
///
/// `layout` and `estimate` run on any thread: a presenter keeps no mutable state.
public protocol TranscriptPresenter: AnyObject {
    /// Lays out one block at `context.width`.
    func layout(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> LaidBlock
    /// The block's height before layout (close is enough: anchoring absorbs the difference).
    func estimate(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double
    /// Tool output lines shown before "N more lines" (Int.max: never fold).
    var toolFoldLines: Int { get }
    /// Whether a closed fence's last line is left out when it is empty (`StreamingCode.tsx`: "a final newline as the end
    /// of the last line, not an extra empty row").
    var trimsFences: Bool { get }
    /// Whether a rectangle's edges draw on whole pixels, as a browser's do (else where they are laid out, blended).
    var snapsEdges: Bool { get }
    /// Whether a full stop ends a word, as a browser's words go: "notes.md" is two, 3.14 one. The system's text has "notes.md" as one.
    var stopsEndWords: Bool { get }
    /// The colors `ColorIndex` values name, per appearance.
    func palette(dark: Bool) -> TranscriptPalette
    /// The items whose ``RowOffer`` shows while the pointer is on `item` of `items` (a turn's buttons, for its rows).
    func revealed(by item: Int, in items: [TranscriptItem]) -> [Int]
    /// Whether what `item` offers fades in and out, or is there at once.
    func fades(_ item: TranscriptItem) -> Bool
    /// How far across a view this wide a row takes the pointer: beside it, the pointer is on no row.
    func reach(width: CGFloat) -> ClosedRange<CGFloat>
    /// Whether `item` is the transcript's chrome (a reply's action row) rather than content: copy leaves it out
    /// and never treats it as a tool call, and accessibility shows only its controls (each a button).
    func isChrome(_ item: TranscriptItem) -> Bool
    /// Whether a reader can comment on words of `item`: a reply, by its leaves (``TranscriptNote``).
    func takesNotes(_ item: TranscriptItem) -> Bool
    /// The mark of a button that just did what it says (``TranscriptViewport/did(_:ofItem:saying:)``); nil: it keeps its own.
    var doneIcon: String? { get }
    /// What the transcript draws over the words for their comments; nil: it draws none.
    func drawn(_ part: NotePart, context: BlockLayoutContext) -> NoteCard?
    /// What VoiceOver says before an item's text ("Tool call, Run tests, completed. "); nil for the default. A
    /// row whose text already says what it is (a folded "Worked for 0s") returns "".
    func accessibilityKind(_ item: TranscriptItem) -> String?
    /// A line page copy writes before `block`'s text: what the pane draws above it as text the page copies (a
    /// code card's language header).
    func pageCopyPrefix(_ block: Block, item: TranscriptItem) -> String?
    /// The selection's fill when its ends sit in these items and blocks (a page fits its `::selection` to the
    /// surfaces under it); `ColorRole.selection` for the default.
    func selectionColor(ends: [(item: TranscriptItem, block: BlockKind)]) -> ColorIndex
    /// How wide `block`'s line runs unwrapped, its padding inside the box it scrolls in included: `bytes` is its text.
    /// Asked once for each line of a box whose lines scroll sideways together (``SidewaysBox/shared``).
    func lineWidth(_ block: Block, bytes: UnsafeBufferPointer<UInt8>) -> CGFloat
    /// Whether an item's output lines scroll sideways in a box that grows by its thumb's lane when they run past it: its
    /// last line is then laid out knowing how wide they run (``BlockLayoutContext/runWidth``).
    func keepsLane(_ item: TranscriptItem) -> Bool
    /// The box an item's output or diff lines show in, once they are taller than it (nil: they show whole). `context` has
    /// the width of the widest line when the item keeps a lane.
    func lineBox(_ item: TranscriptItem, context: BlockLayoutContext) -> ScrollBoxRule?
    /// Whether an item's `lines` output lines are taller than their box, laid out without the room its scrollbar takes: they
    /// are then laid out beside it (``BlockLayoutContext/boxed``).
    func overflowsBox(_ item: TranscriptItem, lines: Int, context: BlockLayoutContext) -> Bool
    /// The room over what `item` shows, from its first block's top: the gap to the row above it.
    func head(of item: TranscriptItem, context: BlockLayoutContext) -> Double
    /// The room over a page's first row, which a page does not count when it brings a row into view.
    var pageHead: Double { get }
    /// How far under the row's top what `item` shows begins, when its control `action` is at the item's foot and opens or closes
    /// what is over it (nil: any other control). The control keeps its place once that is out of view.
    func foot(of item: TranscriptItem, under action: String, context: BlockLayoutContext) -> Double?
    /// The runs of items an item is in, the outermost first: those next to each other with one name share a box.
    func runs(_ item: TranscriptItem) -> [String]
    /// The box of the run whose first item stands under `opening`.
    func runBox(after opening: TranscriptItem?, context: BlockLayoutContext) -> ScrollBoxRule
}

public extension TranscriptPresenter {
    var toolFoldLines: Int { 12 }
    var trimsFences: Bool { false }
    var snapsEdges: Bool { false }
    var stopsEndWords: Bool { false }
    func isChrome(_ item: TranscriptItem) -> Bool { false }
    func takesNotes(_ item: TranscriptItem) -> Bool { false }
    var doneIcon: String? { nil }
    func drawn(_ part: NotePart, context: BlockLayoutContext) -> NoteCard? { nil }
    func revealed(by item: Int, in items: [TranscriptItem]) -> [Int] { [] }
    func fades(_ item: TranscriptItem) -> Bool { true }
    func reach(width: CGFloat) -> ClosedRange<CGFloat> { -.infinity ... .infinity }
    func accessibilityKind(_ item: TranscriptItem) -> String? { nil }
    func pageCopyPrefix(_ block: Block, item: TranscriptItem) -> String? { nil }
    func selectionColor(ends: [(item: TranscriptItem, block: BlockKind)]) -> ColorIndex { ColorRole.selection.rawValue }
    func lineWidth(_ block: Block, bytes: UnsafeBufferPointer<UInt8>) -> CGFloat { 0 }
    func keepsLane(_ item: TranscriptItem) -> Bool { false }
    func overflowsBox(_ item: TranscriptItem, lines: Int, context: BlockLayoutContext) -> Bool { false }
    func lineBox(_ item: TranscriptItem, context: BlockLayoutContext) -> ScrollBoxRule? { nil }
    func foot(of item: TranscriptItem, under action: String, context: BlockLayoutContext) -> Double? { nil }
    func head(of item: TranscriptItem, context: BlockLayoutContext) -> Double { 0 }
    var pageHead: Double { 0 }
    func runs(_ item: TranscriptItem) -> [String] { [] }
    func runBox(after opening: TranscriptItem?, context: BlockLayoutContext) -> ScrollBoxRule { ScrollBoxRule(height: .infinity) }
}

/// CSS-style line height: a multiple of the font's ascent plus descent, or a fixed height in points. Half the
/// difference goes above the text, half below (CSS's half-leading).
public enum LineHeight: Sendable {
    case multiple(CGFloat)
    case fixed(CGFloat)
    /// A fixed height set as Chromium sets it (`FontHeight::AddLeading`): the font's ascent and descent are whole pixels, and
    /// so is the room over them, the smaller half. Split evenly, 14 px prose on 22.75 stood 16.67 down, where the page has 16.
    case page(CGFloat)

    func height(ascent: CGFloat, descent: CGFloat) -> CGFloat {
        switch self {
        case .multiple(let factor): return ceil((ascent + descent) * factor)
        case .fixed(let points), .page(let points): return points
        }
    }

    /// How far under the top of a line `height` tall its baseline is.
    func baseline(height: CGFloat, ascent: CGFloat, descent: CGFloat) -> CGFloat {
        guard case .page = self else { return (height - (ascent + descent)) / 2 + ascent }
        let ascent = ascent.rounded(), descent = descent.rounded()
        return ascent + ((height - ascent - descent) / 2).rounded(.down)
    }

    var isPage: Bool { if case .page = self { true } else { false } }
}

/// Lines of laid-out text and their glyphs, in block coordinates.
public struct TextLayout {
    public var lines: [LaidLine] = []
    public var glyphs: [PlacedGlyph] = []
    /// Inline code backgrounds.
    public var rects: [PlacedRect] = []
    /// Icons among the words (``InlineRoom/icon``).
    public var icons: [PlacedIcon] = []
    /// Where the boxes among the words are (``InlineRoom/box``), without the room around them, each by its place in the string.
    public var boxes: [(index: Int, rect: CGRect)] = []
    /// The bottom of the last line.
    public var bottom: CGFloat
    /// The widest line's width.
    public var maxLineWidth: CGFloat = 0
    public var string: NSAttributedString
    public var links: [String]
    public var linkRanges: [(NSRange, Int)] = []

    /// Moves everything by (dx, dy) (right-aligned bubbles, centered captions).
    public mutating func offset(dx: CGFloat, dy: CGFloat) {
        guard dx != 0 || dy != 0 else { return }
        for i in lines.indices {
            lines[i].origin.x += dx; lines[i].origin.y += dy; lines[i].top += dy; lines[i].bottom += dy
        }
        for i in glyphs.indices { glyphs[i].x += Float(dx); glyphs[i].y += Float(dy) }
        for i in rects.indices { rects[i].rect = rects[i].rect.offsetBy(dx: dx, dy: dy) }
        for i in icons.indices { icons[i].rect = icons[i].rect.offsetBy(dx: dx, dy: dy) }
        for i in boxes.indices { boxes[i].rect = boxes[i].rect.offsetBy(dx: dx, dy: dy) }
        bottom += dy
    }
}

/// Inline code's background, as a presenter wants it.
public struct InlineCodeStyle: Sendable {
    public var background: ColorIndex
    public var radius: CGFloat
    public var padX: CGFloat
    public var padY: CGFloat
    /// The room beside a span's letters is characters of its own (``InlineRoom``), which stay with them where a line ends.
    public var led = false
    public init(background: ColorIndex, radius: CGFloat = 4, padX: CGFloat = 3, padY: CGFloat = 2, led: Bool = false) {
        self.background = background; self.radius = radius; self.padX = padX; self.padY = padY; self.led = led
    }
}

public enum TextLayoutEngine {
    /// Breaks `builder`'s string into lines of at most `width` (no wrapping: one line per newline), from `top`, and
    /// reads back the glyphs CoreText chose (fallback fonts included). The shared text path of every presenter.
    /// `hanging`: each wrapped line after the first starts that far in and is that much narrower (CSS
    /// `padding-inline-start: 2ch; text-indent: -2ch`). `asPage`: lines end where the pane's page ends them
    /// (``PageLineBreaks``), not where CoreText would.
    public static func layout(_ builder: DisplayBuilder, fonts: TranscriptFonts, left: CGFloat, top: CGFloat,
                              width: CGFloat, lineHeight: LineHeight, wrap: Bool = true,
                              inlineCode: InlineCodeStyle? = nil, hanging: CGFloat = 0, asPage: Bool = false,
                              strut: CTFont? = nil) -> TextLayout {
        let breaks = asPage ? PageLineBreaks(builder.string) : nil, text = TypesetText(builder, inlineCode: inlineCode, breaks: breaks)
        return layout(text, range: NSRange(location: 0, length: text.length), fonts: fonts, left: left, top: top,
                      width: width, lineHeight: lineHeight, wrap: wrap, inlineCode: inlineCode, hanging: hanging,
                      breaks: wrap ? breaks : nil, strut: strut)
    }

    /// Lays out `range` of `text` alone at its own place (a table's cell): its lines keep their indices into the
    /// whole string, so one display text covers every piece, as a page's table is one run of text to select.
    /// `breaks`: where its lines may end (nil: CoreText's own choice). `align`: how far across the room left on its line
    /// each one starts (0 left, 0.5 center, 1 right). `strut`: the block's own font, which every line has room for; each is
    /// then as tall as the page makes it for that and the fonts on it (``PageLineBox``).
    public static func layout(_ text: TypesetText, range: NSRange, fonts: TranscriptFonts, left: CGFloat, top: CGFloat,
                              width: CGFloat, lineHeight: LineHeight, wrap: Bool = true,
                              inlineCode: InlineCodeStyle? = nil, hanging: CGFloat = 0, breaks: PageLineBreaks? = nil,
                              align: CGFloat = 0, strut: CTFont? = nil) -> TextLayout {
        let builder = text.builder
        var result = TextLayout(bottom: top, string: builder.string, links: builder.links)
        let end = min(NSMaxRange(range), text.length)
        guard range.location < end, let typesetter = text.typesetter else { return result }
        var start = range.location
        var cursorY = top
        // The boxes in it with a line of their own, the next one first, and whether the last line was one's.
        var alone = wrap && strut != nil ? builder.alone.filter { $0.range.location >= start && NSMaxRange($0.range) <= end }[...] : [], afterAlone = false
        while start < end {
            let words = builder.string.string as NSString
            if let next = alone.first, words.isBlank(start..<next.range.location) {
                alone.removeFirst()
                // The spaces around it are on its line, and take no room there.
                var stop = NSMaxRange(next.range)
                while stop < end, words.isBlank(stop..<stop + 1) { stop += 1 }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: stop - start))
                let margin = next.box.alone ?? 0, over = (afterAlone ? 0 : margin) + next.box.margin.height
                let baseline = cursorY + over + (next.box.up ?? 0), bottom = baseline + next.box.size.height - (next.box.up ?? 0) + next.box.margin.height
                let x = left + max(0, (width - next.box.width) / 2) - CTLineGetOffsetForStringIndex(line, next.range.location, nil)
                let laid = LaidLine(origin: CGPoint(x: x, y: baseline), ascent: next.box.up ?? 0, descent: next.box.size.height - (next.box.up ?? 0),
                                    top: cursorY + over - next.box.margin.height, bottom: bottom, line: line, range: NSRange(location: start, length: stop - start))
                result.lines.append(laid)
                result.maxLineWidth = max(result.maxLineWidth, next.box.width)
                if let strut { result.boxes += BlockLayout.boxes(of: laid, font: strut) }
                (cursorY, start, afterAlone) = (bottom + margin, stop, true)
                continue
            }
            afterAlone = false
            let indent = result.lines.isEmpty ? 0 : hanging
            let room = Double(max(20, width - indent))
            let suggested = !wrap ? BlockLayout.forcedBreak(words, from: start)
                : breaks?.count(typesetter, from: start, to: end, width: room) ?? CTTypesetterSuggestLineBreak(typesetter, start, room)
            let count = max(1, min(suggested, (alone.first?.range.location ?? end) - start))
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
                - CGFloat(CTLineGetTrailingWhitespaceWidth(line))
            var height = lineHeight.height(ascent: ascent, descent: descent)
            var baseline = cursorY + lineHeight.baseline(height: height, ascent: ascent, descent: descent)
            if let strut {
                let box = PageLineBox.line(builder.string, NSRange(location: start, length: count), height: height, font: strut)
                height = box.above + box.below
                baseline = cursorY + box.above
            }
            let x = left + indent + max(0, width - indent - lineWidth) * align
            let laid = LaidLine(origin: CGPoint(x: x, y: baseline), ascent: ascent, descent: descent, top: cursorY,
                                bottom: cursorY + height, line: line, range: NSRange(location: start, length: count))
            result.lines.append(laid)
            result.maxLineWidth = max(result.maxLineWidth, lineWidth + indent)
            BlockLayout.appendGlyphs(of: line, origin: laid.origin, fonts: fonts, into: &result.glyphs,
                                     rects: &result.rects, lineTop: cursorY, lineHeight: inlineCode == nil ? 0 : height,
                                     inlineCode: inlineCode, wholePixels: lineHeight.isPage)
            if builder.hasRooms {
                result.icons += BlockLayout.icons(of: line, origin: laid.origin)
                if let strut { result.boxes += BlockLayout.boxes(of: laid, font: strut) }
            }
            cursorY += height
            start += count
        }
        result.bottom = cursorY
        if !builder.links.isEmpty {
            let piece = NSRange(location: range.location, length: end - range.location)
            builder.string.enumerateAttribute(TranscriptAttribute.link, in: piece) { value, range, _ in
                if let number = value as? NSNumber { result.linkRanges.append((range, number.intValue)) }
            }
        }
        return result
    }

    /// Lines a block of `bytes` characters takes at `columns` characters a line, plus its hard line breaks.
    public static func estimatedLines(bytes: Int, newlines: Int, columns: Int) -> Int {
        max(1, (bytes + max(1, columns) - 1) / max(1, columns)) + newlines
    }

    /// Hard line breaks inside a block.
    public static func newlines(in block: Block, item: TranscriptItem) -> Int {
        let start = Int(block.start)
        let end = min(Int(block.end), item.text.count)
        guard start < end else { return 0 }
        return item.text.withUnsafeBufferPointer { buffer in
            var count = 0
            var offset = start
            let slice = UnsafeBufferPointer(rebasing: buffer[0..<end])
            while offset < end {
                let next = BlockScanner.lineEnd(slice, from: offset)
                if next < end { count += 1 }
                offset = next + 1
            }
            return count
        }
    }

    /// A font's ascent plus descent.
    public static func naturalHeight(_ font: CTFont) -> CGFloat { CTFontGetAscent(font) + CTFontGetDescent(font) }
}

/// The neutral look the package started with: a fallback for tests and benches, not either app's design.
public final class DefaultTranscriptPresenter: TranscriptPresenter {
    public init() {}
    public let toolFoldLines = 12

    public func layout(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> LaidBlock {
        BlockLayout.layoutDefault(block, item: item, context: context)
    }

    public func estimate(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double {
        BlockLayout.estimateDefault(block, item: item, context: context)
    }

    public func palette(dark: Bool) -> TranscriptPalette { dark ? .dark : .light }
}

private extension NSString {
    /// Whether every character of `range` is a space or a line end.
    func isBlank(_ range: Range<Int>) -> Bool { range.allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains(character(at: $0)) } }
}

/// A display string typeset once (inline code's room included), for laying out several pieces of it at their own
/// places with ``TextLayoutEngine/layout(_:range:fonts:left:top:width:lineHeight:wrap:inlineCode:hanging:)``.
public struct TypesetText {
    public let builder: DisplayBuilder
    let typesetter: CTTypesetter?
    public let length: Int

    /// `breaks`: where the page may end its lines, whose long words are then in the page's pieces (``PageLineBreaks/apart(_:)``).
    public init(_ builder: DisplayBuilder, inlineCode: InlineCodeStyle?, breaks: PageLineBreaks? = nil) {
        self.builder = builder
        let string = breaks?.apart(builder.string) ?? builder.string
        let attributed = BlockLayout.paddingInlineCode(string, pad: inlineCode?.led == true ? 0 : inlineCode?.padX ?? 0) as CFAttributedString
        length = CFAttributedStringGetLength(attributed)
        typesetter = length > 0 ? CTTypesetterCreateWithAttributedString(attributed) : nil
    }
}
