import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// A reply's table as the pane draws it (`conversation.css` `.cv-table-block`, `.cv-table`): as wide as its text,
/// centered in the column, 12.25 px text on 23 px lines; header cells 600 weight, padding 11/22/1.75/0 over a 1 px
/// strong rule; body cells padding 8.5/22/8.5/0 over a 1 px 9 % rule, the first column 600 weight; the last column has
/// no right padding, and its first row keeps the corner actions' 56 px. A table wider than the column shares it as the
/// engine's auto table layout does: each column between its longest word and its text on one line; one whose words do not
/// fit keeps them whole and scrolls sideways in the column, over a lane for its thumb (`.cv-table-wrap`). A header with no
/// words draws no row (`TableBlock.tsx` `hasHeader`), and a column's text sits as its separator says (`:---:`, `---:`).
///
/// Its text is the page's: cells joined by tabs, rows by newlines (what a browser's own copy of a table writes,
/// verifier on 558bb23: React copied the rows as TSV), each cell laid out at its own place from that one string, so
/// a drag highlights the cells it crosses and copy and VoiceOver read them.
struct MacAgentPaneTable {
    var regular: MarkdownTextStyle
    var bold: MarkdownTextStyle
    var inlineCode: InlineCodeStyle
    var fonts: TranscriptFonts

    struct Result {
        var glyphs: [PlacedGlyph] = []
        var rects: [PlacedRect] = []
        var lines: [LaidLine] = []
        var text = ""
        var links: [String] = []
        var linkRanges: [(NSRange, Int)] = []
        var bottom: CGFloat
        /// The box it scrolls in, when it is wider than the column.
        var sideways: SidewaysBox?
    }

    func layout(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, left: CGFloat, width: CGFloat,
                top: CGFloat) -> Result {
        var rows = Self.rows(bytes, range)
        var header = rows.count > 1 && rows[1].separator
        let aligns = header ? rows[1].cells.map { Self.align(bytes, $0) } : []
        if header { rows.remove(at: 1) }
        if header, rows.count > 1, rows[0].cells.allSatisfy(\.isEmpty) {
            rows.remove(at: 0)
            header = false
        }
        let columns = rows.map { $0.cells.count }.max() ?? 0
        var result = Result(bottom: top)
        guard columns > 0 else { return result }
        // The table's one string: each cell's text, a tab between cells, a newline between rows.
        var builder = DisplayBuilder()
        var cells: [[NSRange]] = []
        for (r, row) in rows.enumerated() {
            if r > 0 { builder.append("\n", font: regular.body, color: MacColor.text.index) }
            var ranges: [NSRange] = []
            for (c, cell) in row.cells.enumerated() {
                if c > 0 { builder.append("\t", font: regular.body, color: MacColor.text.index) }
                let style = (header && r == 0) || c == 0 ? bold : regular
                let start = builder.utf16Length
                InlineMarkdown.append(bytes, cell, style: style, base: style.body, color: MacColor.text.index, into: &builder)
                ranges.append(NSRange(location: start, length: builder.utf16Length - start))
            }
            cells.append(ranges)
        }
        let text = TypesetText(builder, inlineCode: inlineCode), breaks = PageLineBreaks(builder.string)
        let codeLine = Self.lineHeight(of: [regular.body, regular.code]) - Self.line
        func cell(_ range: NSRange, left: CGFloat, top: CGFloat, width: CGFloat, align: CGFloat = 0) -> TextLayout {
            TextLayoutEngine.layout(text, range: range, fonts: fonts, left: left, top: top, width: width,
                                    lineHeight: .fixed(Self.line), wrap: true, inlineCode: inlineCode, breaks: breaks,
                                    align: align, codeLine: codeLine)
        }
        // A cell's right padding: 22; the last column's cells none, but its first row the corner buttons' room (Open,
        // Copy: `data-actions="corner"`, `--cv-table-tools-width` and 4).
        func pad(_ r: Int, _ c: Int) -> CGFloat { c < columns - 1 ? 22 : r == 0 ? 56 : 0 }
        // As wide as the text to the page's 1/64 px, never to a whole one: ten columns rounded up ran 5 px wide.
        func columnWidths(_ text: (NSRange) -> CGFloat) -> [CGFloat] {
            var widths = [CGFloat](repeating: 0, count: columns)
            for (r, row) in cells.enumerated() {
                for (c, range) in row.enumerated() { widths[c] = max(widths[c], ceil(text(range) * 64) / 64 + pad(r, c)) }
            }
            return widths
        }
        func oneLine(_ range: NSRange) -> CGFloat { cell(range, left: 0, top: 0, width: 10_000).maxLineWidth }
        var widths = columnWidths(oneLine)
        let most = widths.reduce(0, +)
        if most > width {
            let words = columnWidths { range in breaks.pieces(range).map(oneLine).max() ?? 0 }
            let least = words.reduce(0, +)
            widths = least >= width ? words
                : zip(words, widths).map { $0 + ($1 - $0) * (width - least) / (most - least) }
        }
        let tableWidth = widths.reduce(0, +)
        let x0 = left + max(0, (width - tableWidth) / 2)
        var y = top
        for (r, row) in cells.enumerated() {
            let head = header && r == 0
            let padTop: CGFloat = head ? 11 : 8.5, padBottom: CGFloat = head ? 1.75 : 8.5
            var x = x0, bottom = y + padTop + Self.line
            for c in 0..<columns {
                if c < row.count {
                    let laid = cell(row[c], left: x, top: y + padTop, width: max(20, widths[c] - pad(r, c) + 0.05),
                                    align: aligns.indices.contains(c) ? aligns[c] : 0)
                    result.glyphs += laid.glyphs
                    result.rects += laid.rects
                    result.lines += laid.lines
                    result.linkRanges += laid.linkRanges
                    bottom = max(bottom, laid.bottom)
                }
                x += widths[c]
            }
            y = bottom + padBottom
            result.rects.append(PlacedRect(rect: CGRect(x: x0, y: y, width: tableWidth, height: 1),
                                           color: head ? MacColor.strongRule.index : MacColor.tableRule.index))
            y += 1
        }
        result.text = builder.string.string
        result.links = builder.links
        if tableWidth > width + 0.5 {
            y += SidewaysBox.Thumb.page.lane
            result.sideways = SidewaysBox(rect: CGRect(x: left, y: top, width: width, height: y - top), content: tableWidth,
                                          key: Int32(range.lowerBound), edges: .fade(24), thumb: .page)
        }
        result.bottom = y
        return result
    }

    /// The table's line height (`--cv-table-line-height`: the reading size's 23/14).
    private static let line: CGFloat = 23

    /// How tall the page makes a line holding text in each of `fonts`, all at ``line``: each sits by its own whole-pixel
    /// ascent and descent with the room left split above and below it (Chromium `FontHeight::AddLeading`), so a line of
    /// 12.25 px text with 11.375 px code in it is 24 (verify on c6a88ce: rows with code 42 px in React, 41 in Metal).
    private static func lineHeight(of fonts: [CTFont]) -> CGFloat {
        var above: CGFloat = 0, below: CGFloat = 0
        for font in fonts {
            let ascent = CTFontGetAscent(font).rounded(), descent = CTFontGetDescent(font).rounded()
            let top = ascent + ((line - ascent - descent) / 2).rounded(.down)
            above = max(above, top)
            below = max(below, line - top)
        }
        return above + below
    }

    /// Where a separator cell puts its column's text: 0 left, 0.5 center, 1 right.
    private static func align(_ bytes: UnsafeBufferPointer<UInt8>, _ cell: Range<Int>) -> CGFloat {
        guard !cell.isEmpty, bytes[cell.upperBound - 1] == UInt8(ascii: ":") else { return 0 }
        return bytes[cell.lowerBound] == UInt8(ascii: ":") && cell.count > 1 ? 0.5 : 1
    }

    /// The table's rows: each line's cells between its pipes (outer pipes optional), trimmed; a row of only
    /// dashes, colons and pipes is the header's separator.
    private static func rows(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> [(cells: [Range<Int>], separator: Bool)] {
        var rows: [(cells: [Range<Int>], separator: Bool)] = []
        var lineStart = range.lowerBound
        while lineStart < range.upperBound {
            var lineEnd = lineStart
            while lineEnd < range.upperBound, bytes[lineEnd] != 10 { lineEnd += 1 }
            var start = lineStart, end = lineEnd
            while start < end, bytes[start] == 32 || bytes[start] == 9 { start += 1 }
            while end > start, bytes[end - 1] == 32 || bytes[end - 1] == 9 || bytes[end - 1] == 13 { end -= 1 }
            if start < end, bytes[start] == UInt8(ascii: "|") { start += 1 }
            if end > start, bytes[end - 1] == UInt8(ascii: "|"), end - 1 == start || bytes[end - 2] != UInt8(ascii: "\\") { end -= 1 }
            if start < end {
                var cells: [Range<Int>] = []
                var separator = true
                var cellStart = start, i = start
                while i <= end {
                    if i == end || (bytes[i] == UInt8(ascii: "|") && (i == start || bytes[i - 1] != UInt8(ascii: "\\"))) {
                        var a = cellStart, b = i
                        while a < b, bytes[a] == 32 { a += 1 }
                        while b > a, bytes[b - 1] == 32 { b -= 1 }
                        cells.append(a..<b)
                        cellStart = i + 1
                    } else if ![UInt8(ascii: "-"), UInt8(ascii: ":"), 32].contains(bytes[i]) {
                        separator = false
                    }
                    i += 1
                }
                rows.append((cells: cells, separator: separator))
            }
            lineStart = lineEnd + 1
        }
        return rows
    }
}
