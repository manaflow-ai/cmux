import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// A reply's table as the pane draws it (`conversation.css` `.cv-table-block`, `.cv-table`): as wide as its text,
/// centered in the column, 12.25 px text on 23 px lines; header cells 600 weight, padding 11/22/1.75/0 over a 1 px
/// strong rule; body cells padding 8.5/22/8.5/0 over a 1 px 9 % rule, the first column 600 weight; the last column has
/// no right padding, and its first row keeps the corner actions' 56 px. A table wider than the column shares it as the
/// engine's auto table layout does: each column between its longest word and its text on one line.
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
    }

    func layout(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, left: CGFloat, width: CGFloat,
                top: CGFloat) -> Result {
        var rows = Self.rows(bytes, range)
        let header = rows.count > 1 && rows[1].separator
        if header { rows.remove(at: 1) }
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
        let text = TypesetText(builder, inlineCode: inlineCode)
        func cell(_ range: NSRange, left: CGFloat, top: CGFloat, width: CGFloat) -> TextLayout {
            TextLayoutEngine.layout(text, range: range, fonts: fonts, left: left, top: top, width: width,
                                    lineHeight: .fixed(23), wrap: true, inlineCode: inlineCode)
        }
        // A cell's right padding: 22; the last column's cells none, but its first row the corner buttons' room (Open,
        // Copy: `data-actions="corner"`, `--cv-table-tools-width` and 4).
        func pad(_ r: Int, _ c: Int) -> CGFloat { c < columns - 1 ? 22 : r == 0 ? 56 : 0 }
        func columnWidths(_ text: (NSRange) -> CGFloat) -> [CGFloat] {
            var widths = [CGFloat](repeating: 0, count: columns)
            for (r, row) in cells.enumerated() {
                for (c, range) in row.enumerated() { widths[c] = max(widths[c], ceil(text(range)) + pad(r, c)) }
            }
            return widths
        }
        func oneLine(_ range: NSRange) -> CGFloat { cell(range, left: 0, top: 0, width: 10_000).maxLineWidth }
        var widths = columnWidths(oneLine)
        let most = widths.reduce(0, +)
        if most > width {
            let words = columnWidths { range in Self.words(builder.string.string, range).map(oneLine).max() ?? 0 }
            let least = words.reduce(0, +)
            // Words that cannot fit: the page scrolls the table sideways in its box; here it is fit to the column.
            widths = least >= width ? words.map { $0 * width / least }
                : zip(words, widths).map { $0 + ($1 - $0) * (width - least) / (most - least) }
        }
        let tableWidth = min(width, widths.reduce(0, +))
        let x0 = left + max(0, (width - tableWidth) / 2)
        var y = top
        for (r, row) in cells.enumerated() {
            let head = header && r == 0
            let padTop: CGFloat = head ? 11 : 8.5, padBottom: CGFloat = head ? 1.75 : 8.5
            var x = x0, bottom = y + padTop + 23
            for c in 0..<columns {
                if c < row.count {
                    let laid = cell(row[c], left: x, top: y + padTop, width: max(20, widths[c] - pad(r, c)))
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
        result.bottom = y
        return result
    }

    /// The pieces of `range` a line may break between.
    private static func words(_ text: String, _ range: NSRange) -> [NSRange] {
        let tokens = CFStringTokenizerCreate(nil, text as CFString, CFRange(location: range.location, length: range.length),
                                             kCFStringTokenizerUnitLineBreak, nil)
        var words: [NSRange] = []
        while !CFStringTokenizerAdvanceToNextToken(tokens).isEmpty {
            let token = CFStringTokenizerGetCurrentTokenRange(tokens)
            words.append(NSRange(location: token.location, length: token.length))
        }
        return words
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
