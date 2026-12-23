import Foundation

/// What a copy of leaves writes: the elements the page would clone for the selection (`selectionCopy.ts` `selectionHtml`,
/// `transcriptSelectionCopy.ts`), written as clean HTML and as that HTML's Markdown (`richClipboard.ts` `htmlMarkdown`).
struct RichCopy {
    /// Some of a leaf's words, and how they are marked.
    private struct Piece {
        var text: String
        var style: RichRun.Style
        var link: RichLink?
        /// Written in place of the words (`RichLink/copy`), so whole even when the selection has only some of them.
        var replaced = false

        var marks: [Mark] {
            var marks: [Mark] = []
            if style.contains(.bold) { marks.append(.bold) }
            if style.contains(.struck) { marks.append(.struck) }
            if style.contains(.italic) { marks.append(.italic) }
            if replaced { return marks }
            if let link, let href = link.href, InlineMarkdown.isAllowedLink(href) { marks.append(.link(href, link)) }
            if style.contains(.code), !style.contains(.mono) { marks.append(.code) }
            return marks
        }
    }

    /// The element around words: `strong`, `del`, `em`, `a`, `code`.
    private enum Mark: Equatable {
        case bold, struck, italic, link(String, RichLink), code

        var tags: (open: String, close: String) {
            switch self {
            case .bold: ("<strong>", "</strong>")
            case .struck: ("<del>", "</del>")
            case .italic: ("<em>", "</em>")
            case .code: ("<code>", "</code>")
            case .link(let href, _): ("<a href=\"\(CopyWriter.escape(href))\">", "</a>")
            }
        }
    }

    private indirect enum Inline {
        case text(String)
        /// As typed: its spaces are its own.
        case literal(String)
        case marked(Mark, [Inline])
    }

    private indirect enum Node {
        /// A `<p>`; `own`: an item's own words, in none.
        case words([Inline], own: Bool)
        case heading(Int, [Inline])
        case rule
        case code(tag: String, String)
        case table([[[Inline]]], header: Bool)
        /// `first`: its first item's number; nil: bullets.
        case list(first: Int?, items: [[Node]])
        case quote([Node])
    }

    /// A leaf's element, and what of the lists and quotes it is in the copy has.
    private struct Drawn {
        var within: ArraySlice<RichLeaf.Box>, node: Node
    }

    private let item: TranscriptItem
    private let leaves: [RichLeaf]
    private var nodes: [Node] = []
    /// The whole selection is inside one leaf and does not cover it: its words alone.
    private var inline: [Inline]?
    private var hasMath = false
    private var lines: [String] = []

    /// Leaves `range` of `item`, the first from scalar `from` of its words on, the last up to scalar `to` (nil: whole).
    /// `alone`: the selection has nothing else in it.
    init?(_ item: TranscriptItem, _ range: ClosedRange<Int>, from: Int, to: Int?, alone: Bool) {
        guard let leaves = item.leaves, leaves.indices.contains(range.lowerBound), leaves.indices.contains(range.upperBound) else { return nil }
        self.item = item
        self.leaves = leaves
        var drawn: [Drawn] = []
        // What holds the whole selection is not in its copy (`Range.cloneContents`), but for the list it is in.
        let shared = alone ? zip(leaves[range.lowerBound].within, leaves[range.upperBound].within).prefix { $0 == $1 }.count : 0
        for index in range {
            let leaf = leaves[index]
            let start = index == range.lowerBound ? from : 0, end = index == range.upperBound ? to : nil
            let whole = start == 0 && end == nil
            let node: Node
            switch leaf.kind {
            case .rule: node = .rule
            case .code(let code):
                let text = String(decoding: item.text[leaf.start..<leaf.end], as: UTF8.self)
                node = .code(tag: Self.tag(code.tag), text)
                lines.append(text)
            case .table(let table):
                let (rows, first) = cells(table, leaf, start, end)
                node = .table(rows.map { $0.map { Self.nest($0[...], []) } }, header: table.header && first)
                lines += rows.map { row in row.map { $0.map(\.text).joined() }.joined(separator: "\t") }
            case .strip: continue
            // Its source, though a picture shows. Else that is the leaf after it, under why there is none.
            case .chart(let chart) where chart.live != nil && chart.source.isEmpty:
                // Its host said what it is called and no more: its title, as the page's copy.
                guard !chart.label.isEmpty else { continue }
                node = .words([.text(chart.label)], own: leaf.own)
                lines.append(chart.label)
            case .chart(let chart) where !chart.showsSource:
                node = .code(tag: Self.tag(chart.tag), chart.source)
                lines.append(chart.source)
            case .pictures, .chart:
                // Their captions alone: a picture has no words.
                let words = String(String.UnicodeScalarView(String(decoding: item.text[leaf.start..<leaf.end], as: UTF8.self).unicodeScalars.prefix(end ?? .max).dropFirst(start)))
                guard !words.isEmpty else { continue }
                lines.append(words)
                node = .words(Self.nest([Piece(text: words, style: [], link: nil)][...], []), own: leaf.own)
            case .hit:
                let words = String(String.UnicodeScalarView(String(decoding: item.text[leaf.start..<leaf.end], as: UTF8.self).unicodeScalars.prefix(end ?? .max).dropFirst(start)))
                lines.append(words)
                if range.count == 1, alone { inline = [.literal(words)]; return }
                if let last = drawn.last, case .words(let before, let own) = last.node {
                    drawn[drawn.count - 1].node = .words(before + [.literal("\n" + words)], own: own)
                    continue
                }
                node = .words([.literal(words)], own: leaf.own)
            case .paragraph, .heading, .note:
                var pieces = self.pieces(leaf.runs, at: leaf.start, start, end)
                lines.append(pieces.map(\.text).joined())
                if range.count == 1, alone, leaf.typed != nil { inline = [.literal(pieces.map(\.text).joined())]; return }
                if range.count == 1, alone, !whole {
                    // Inside one element the copy is its words, without it: a double click on a bold word copies the word.
                    let around = pieces.first?.marks.filter { mark in pieces.allSatisfy { $0.marks.contains(mark) } } ?? []
                    inline = Self.nest(pieces[...], around)
                    return
                }
                if range.count == 1, alone, leaf.own { inline = Self.nest(pieces[...], []); return }
                // A row of pictures copies as nothing.
                if pieces.allSatisfy(\.text.isEmpty), !leaf.runs.isEmpty { pieces = [] }
                let words = leaf.typed == nil ? Self.nest(pieces[...], []) : [.literal(pieces.map(\.text).joined())]
                if leaf.typed == .goesOn, let last = drawn.last, case .words(let before, let own) = last.node {
                    drawn[drawn.count - 1].node = .words(before + [.literal("\n")] + words, own: own)
                    continue
                }
                if case .heading(let level) = leaf.kind { node = .heading(level, words) } else { node = .words(words, own: leaf.own) }
            }
            drawn.append(Drawn(within: leaf.within.dropFirst(shared), node: node))
        }
        nodes = Self.tree(drawn[...], renumbers: !alone, top: true)
    }

    // MARK: Words

    /// The pieces of `runs`, whose bytes start at `start`, from scalar `from` to scalar `to` of them.
    private mutating func pieces(_ runs: [RichRun], at start: Int, _ from: Int, _ to: Int?) -> [Piece] {
        var pieces: [Piece] = [], byte = start, scalar = 0, index = 0
        while index < runs.count {
            let run = runs[index]
            if run.style.contains(.math) { hasMath = true }
            // Its words are one: a run each for the parts of a chip's label.
            var last = index
            if let link = run.link, link.copy != nil, run.equation == nil { while last + 1 < runs.count, runs[last + 1].link == link { last += 1 } }
            let length = runs[index...last].reduce(0) { $0 + $1.length }
            let text = String(decoding: item.text[byte..<min(byte + length, item.text.count)], as: UTF8.self), count = text.unicodeScalars.count
            let low = max(0, from - scalar), high = min(count, (to ?? .max) - scalar)
            if low < high {
                if let copy = run.link?.copy {
                    pieces.append(Piece(text: copy, style: run.style.subtracting(.code), link: nil, replaced: true))
                } else {
                    let words = low == 0 && high == count ? text : String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(low).prefix(high - low)))
                    pieces.append(Piece(text: words, style: run.style, link: run.link))
                }
            }
            byte += length
            scalar += count
            index = last + 1
        }
        return pieces
    }

    /// The table's rows and cells the selection has some of, and whether its first row is one of them. A tab or a newline between
    /// them is no cell's.
    private mutating func cells(_ table: RichTable, _ leaf: RichLeaf, _ from: Int, _ to: Int?) -> (rows: [[[Piece]]], first: Bool) {
        var rows: [[[Piece]]] = [], first = false, byte = leaf.start, scalar = 0
        for (r, row) in table.rows.enumerated() {
            if r > 0 { byte += 1; scalar += 1 }
            var cells: [[Piece]] = []
            for (c, runs) in row.enumerated() {
                if c > 0 { byte += 1; scalar += 1 }
                let length = runs.reduce(0) { $0 + $1.length }
                let count = String(decoding: item.text[byte..<min(byte + length, item.text.count)], as: UTF8.self).unicodeScalars.count
                if scalar + count >= from, scalar <= to ?? .max { cells.append(pieces(runs, at: byte, from - scalar, to.map { $0 - scalar })) }
                byte += length
                scalar += count
            }
            guard !cells.isEmpty else { continue }
            if r == 0 { first = true }
            rows.append(cells)
        }
        return (rows, first)
    }

    /// The pieces in the elements they are marked by, but `around`: the mark that runs longest is the outer one.
    private static func nest(_ pieces: ArraySlice<Piece>, _ around: [Mark]) -> [Inline] {
        var out: [Inline] = [], index = pieces.startIndex
        while index < pieces.endIndex {
            let marks = pieces[index].marks.filter { !around.contains($0) }
            var best: (mark: Mark, end: Int)?
            for mark in marks {
                let end = pieces[index...].firstIndex { !$0.marks.contains(mark) } ?? pieces.endIndex
                if end > best?.end ?? index { best = (mark, end) }
            }
            guard let outer = best else {
                out.append(.text(pieces[index].text))
                index += 1
                continue
            }
            out.append(.marked(outer.mark, nest(pieces[index..<outer.end], around + [outer.mark])))
            index = outer.end
        }
        return out
    }

    // MARK: Blocks

    /// `drawn` in the lists and quotes they are in. A list cut at its start keeps its own first number in a reply's copy
    /// (its clone's `start` is the list's), unless the selection is in that list (`top`) or crosses messages (`renumbers`).
    private static func tree(_ drawn: ArraySlice<Drawn>, renumbers: Bool, top: Bool) -> [Node] {
        var out: [Node] = [], index = drawn.startIndex
        while index < drawn.endIndex {
            guard let box = drawn[index].within.first else {
                out.append(drawn[index].node)
                index += 1
                continue
            }
            let end = drawn[index...].firstIndex { $0.within.first.map { !$0.shares(box) } ?? true } ?? drawn.endIndex
            func inside(_ range: Range<Int>) -> [Node] {
                tree(drawn[range].map { Drawn(within: $0.within.dropFirst(), node: $0.node) }[...], renumbers: renumbers, top: false)
            }
            switch box {
            case .quote: out.append(.quote(inside(index..<end)))
            case .item(_, let first, let from):
                var items: [[Node]] = [], at = index
                while at < end {
                    let next = drawn[at..<end].firstIndex { $0.within.first != drawn[at].within.first } ?? end
                    items.append(inside(at..<next))
                    at = next
                }
                let whole = top && index == drawn.startIndex && end == drawn.endIndex
                out.append(.list(first: first.map { $0 + (renumbers || whole ? from : 0) }, items: items))
            }
            index = end
        }
        return out
    }

    /// The tag a copied card carries (`language-…`), none when it has other characters.
    private static func tag(_ tag: String) -> String {
        tag.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "_+#-".unicodeScalars.contains($0) } ? tag : ""
    }

    // MARK: Markdown

    var markdown: String {
        if let inline { return Self.trimmed(Self.written(inline)) }
        return Self.written(nodes).joined(separator: "\n\n")
    }

    /// A selection in one message with an equation in it is its words, an element a line, each equation as its TeX (`mathCopy.ts`).
    var plain: String { hasMath ? lines.joined(separator: "\n") : markdown }

    private static func trimmed(_ text: String) -> String {
        text.replacing(#/[ \t]+\n/#, with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapsed(_ text: String) -> String { text.replacing(#/\s+/#, with: " ") }

    private static func written(_ words: [Inline]) -> String {
        words.map { word -> String in
            switch word {
            // A `<br>` is a line; any other room between words one space.
            case .literal(let text): return text
            case .text(let text): return text.split(separator: "\n", omittingEmptySubsequences: false).map { collapsed(String($0)) }.joined(separator: "\n")
            case .marked(.code, let words):
                let code = bare(words), fence = code.contains("`") ? "``" : "`"
                return code.isEmpty ? "" : fence + code + fence
            case .marked(.link(let href, _), let words):
                let body = written(words)
                return body.allSatisfy(\.isWhitespace) ? body : body == href ? href : "[\(body)](\(href))"
            case .marked(let mark, let words):
                // Marks hug their words: `** a **` is not bold.
                let body = written(words), sign = mark == .bold ? "**" : mark == .struck ? "~~" : "*"
                let head = body.prefix(while: \.isWhitespace), rest = body.dropFirst(head.count)
                let tail = rest.reversed().prefix(while: \.isWhitespace).count, core = rest.dropLast(tail)
                return core.isEmpty ? body : "\(head)\(sign)\(core)\(sign)\(rest.suffix(tail))"
            }
        }.joined()
    }

    private static func bare(_ words: [Inline]) -> String {
        words.map { word in
            switch word {
            case .text(let text), .literal(let text): text
            case .marked(_, let words): bare(words)
            }
        }.joined()
    }

    private static func written(_ nodes: [Node]) -> [String] {
        nodes.compactMap { node -> String? in
            let text: String
            switch node {
            case .words(let words, _): text = trimmed(written(words))
            case .heading(let level, let words):
                let title = collapsed(written(words)).trimmingCharacters(in: .whitespaces)
                text = title.isEmpty ? "" : String(repeating: "#", count: level) + " " + title
            case .rule: text = "---"
            case .code(let tag, let code):
                let fence = code.contains("```") ? "~~~~" : "```"
                text = "\(fence)\(tag)\n\(code)\n\(fence)"
            case .table(let rows, _):
                let cells = rows.map { $0.map { collapsed(written($0)).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "|", with: "\\|") } }
                let count = cells.map(\.count).max() ?? 0
                let line = { (cells: [String]) in "| " + (0..<count).map { $0 < cells.count ? cells[$0] : "" }.joined(separator: " | ") + " |" }
                text = cells.isEmpty ? "" : ([line(cells[0]), line(Array(repeating: "---", count: count))] + cells.dropFirst().map(line)).joined(separator: "\n")
            case .list(let first, let items):
                text = items.enumerated().map { index, item in
                    let marker = first.map { "\($0 + index). " } ?? "- ", indent = String(repeating: " ", count: marker.count)
                    // An item with paragraphs of its own is loose.
                    let loose = item.contains { if case .words(_, own: false) = $0 { true } else { false } }
                    let lines = written(item).joined(separator: loose ? "\n\n" : "\n").split(separator: "\n", omittingEmptySubsequences: false)
                    return marker + lines.enumerated().map { $0 == 0 || $1.isEmpty ? String($1) : indent + $1 }.joined(separator: "\n")
                }.joined(separator: "\n")
            case .quote(let nodes):
                let quoted = written(nodes).joined(separator: "\n\n")
                text = quoted.isEmpty ? "" : quoted.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
            }
            return text.isEmpty ? nil : text
        }
    }

    // MARK: HTML

    var html: String { inline.map(Self.element) ?? nodes.map(Self.element).joined() }

    private static func element(_ words: [Inline]) -> String {
        words.map { word -> String in
            switch word {
            case .text(let text): return CopyWriter.escape(text).replacingOccurrences(of: "\n", with: "<br>")
            case .literal(let text): return "<span style=\"white-space: pre-wrap;\">\(CopyWriter.escape(text))</span>"
            case .marked(let mark, let words): return mark.tags.open + element(words) + mark.tags.close
            }
        }.joined()
    }

    private static func element(_ node: Node) -> String {
        switch node {
        case .words(let words, let own): return own ? element(words) : words.isEmpty ? "" : "<p>\(element(words))</p>"
        case .heading(let level, let words): return "<h\(level)>\(element(words))</h\(level)>"
        case .rule: return "<hr>"
        case .code(let tag, let code): return "<pre><code\(tag.isEmpty ? "" : " class=\"language-\(tag)\"")>\(CopyWriter.escape(code))</code></pre>"
        case .table(let rows, let header):
            let lines = rows.enumerated().map { index, row in
                let tag = header && index == 0 ? "th" : "td"
                return "<tr>" + row.map { "<\(tag)>\(element($0))</\(tag)>" }.joined() + "</tr>"
            }
            return "<table>\(lines.joined())</table>"
        case .list(let first, let items):
            let tag = first == nil ? "ul" : "ol", start = first.map { $0 == 1 ? "" : " start=\"\($0)\"" } ?? ""
            return "<\(tag)\(start)>" + items.map { "<li>" + $0.map(element).joined() + "</li>" }.joined() + "</\(tag)>"
        case .quote(let nodes): return "<blockquote>" + nodes.map(element).joined() + "</blockquote>"
        }
    }

    /// The words of a page's own copy, each app link and equation as it is written.
    var words: String { lines.joined(separator: "\n") }
}
