import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation

/// A message's blocks (``PageBlock``) and the leaves they are drawn from, kept together so that an edit costs the blocks it
/// touches. Each leaf's place comes from the page's own rules (`conversation.css` from `.cv-md` on): the message is a column
/// with 12 between its blocks, whose margins count only for a card, a table or a chart with a block on both sides; a list is such a
/// column too; in a list item or a quote blocks flow and their margins collapse. In an opened call's argument words keep 4
/// under them wherever they are, and a heading is no larger than they are (`.cv-tool-detail__value.is-markdown`).
public struct PageReply: Sendable {
    public private(set) var blocks: [PageBlock] = []
    /// Every block's leaves.
    public private(set) var rich = RichText()
    /// By block: its first leaf.
    private var tops: [Int] = []
    /// It is the value of an opened call's argument.
    private var isField = false

    /// What an edit changed: the leaves `range` were are `text` now.
    public struct Change: Sendable {
        public var range: Range<Int>
        public var text: RichText
        /// The first leaf there was after the edit's own blocks: from there on they are the same words, if elsewhere now.
        public var same: Int
        public init(range: Range<Int>, text: RichText, same: Int) { self.range = range; self.text = text; self.same = same }

        /// Where the leaf that was at `leaf` is now; nil for one of the edit's own that is gone.
        public func now(_ leaf: Int) -> Int? {
            let more = text.leaves.count - range.count
            return leaf >= same ? leaf + more : leaf < same + more ? leaf : nil
        }
    }

    public init(_ blocks: [PageBlock], field: Bool = false) {
        isField = field
        _ = replace(0..<0, with: blocks)
    }

    /// Puts `new` in the place of blocks `range`.
    @discardableResult
    public mutating func replace(_ range: Range<Int>, with new: [PageBlock]) -> Change {
        // The room over a block depends on the one before it and on whether either ends the message; a block's place, which
        // its buttons name, on how many are before it.
        let old = range.lowerBound > 0 && (blocks[range.lowerBound - 1].isTable || blocks[range.lowerBound - 1].isChart || blocks[range.lowerBound - 1].live != nil) ? range.lowerBound - 1 : range.lowerBound
        let end = new.count != range.count ? blocks.count : min(range.upperBound + 1, blocks.count)
        let kept = end - range.upperBound
        blocks.replaceSubrange(range, with: new)
        let made = old..<(range.lowerBound + new.count + kept)
        let first = old < tops.count ? tops[old] : rich.leaves.count
        let last = end < tops.count ? tops[end] : rich.leaves.count
        let same = range.upperBound < tops.count ? tops[range.upperBound] : rich.leaves.count
        var text = RichText(), starts: [Int] = []
        for index in made {
            starts.append(first + text.leaves.count)
            var maker = PageLeaves(field: isField)
            maker.top(blocks[index], at: index)
            guard !maker.text.leaves.isEmpty else { continue }
            // What was typed after a paste, or pasted after what was typed, is a line down in a copy too.
            if blocks[index].isTyped, blocks[..<index].contains(where: \.isTyped) { maker.text.leaves[0].typed = .goesOn }
            maker.text.leaves[0].above += gap(over: index)
            if isField, index == blocks.count - 1 { maker.text.leaves[maker.text.leaves.count - 1].tail += blocks[index].fieldMargins.under }
            text.append(maker.text)
        }
        let moved = text.leaves.count - (last - first)
        rich.replace(first..<last, with: text)
        tops.replaceSubrange(old..<end, with: starts)
        if moved != 0 { for index in (old + starts.count)..<max(old + starts.count, tops.count) { tops[index] += moved } }
        return Change(range: first..<last, text: text, same: same)
    }

    /// Adds to the last block's code (a fence still open). nil: the last block is no code.
    public mutating func addCode(_ add: String) -> Change? {
        guard case .code(var code)? = blocks.last else { return nil }
        // The block lets go of its text first, so it grows in place.
        blocks[blocks.count - 1] = .rule
        code.code += add
        let last = blocks.count - 1
        return replace(last..<(last + 1), with: [.code(code)])
    }

    /// The room over block `index`: the column's gap and the margins of a card, a table or a chart (0 for the first and the last block).
    /// What was typed and what was pasted follow each other as lines do.
    private func gap(over index: Int) -> CGFloat {
        guard index > 0, !blocks[index - 1].isLiteral, !blocks[index].isLiteral else { return 0 }
        var room: CGFloat = 12
        if index > 1 { room += blocks[index - 1].live?.under ?? (blocks[index - 1].isTable ? 14 : blocks[index - 1].isCard ? 19 : blocks[index - 1].isChart ? 8 : 0) }
        if index < blocks.count - 1 { room += blocks[index].live?.over ?? (blocks[index].isTable ? 6.5 : blocks[index].isChart ? 8 : 0) }
        return isField ? room + blocks[index - 1].fieldMargins.under + blocks[index].fieldMargins.over : room
    }

    /// The leaves of a prompt: what stands over its bubble (`bands`, and right over it who sent it for the person), then these blocks
    /// in the bubble.
    public func prompt(under bands: [PageBand], from sender: PageSender? = nil) -> RichText {
        var text = RichText()
        for band in bands {
            var leaf = RichLeaf(.strip(band.rich(over: true)))
            // `--cv-user-attachment-gap`; what has its own 2 under it keeps 2 less, and the notes' chip 8.
            leaf.tail = band.pieces.contains { $0.p == "notes" } ? 8 : band.look == RichStrip.Look.placed.rawValue ? 4 : 6
            text.leaves.append(leaf)
        }
        if let sender {
            var leaf = RichLeaf(.strip(RichStrip(.sender, [.sender(sender.rich)], over: true)))
            leaf.tail = 2
            text.leaves.append(leaf)
        }
        let first = text.leaves.count
        text.append(rich)
        if first > 0, first < text.leaves.count { text.leaves[first].opens = true }
        if text.leaves.last?.isUnder == true, let words = text.leaves.lastIndex(where: { !$0.isUnder && !$0.isOver }) { text.leaves[words].endsWords = true }
        return text
    }

    /// Whether its last block ends in a code card.
    public var endsInCode: Bool { blocks.last?.isCard == true }
}

extension PageReply: Equatable {
    public static func == (a: PageReply, b: PageReply) -> Bool { a.blocks == b.blocks }
}

extension PageReply: Codable {
    public init(from decoder: Decoder) throws { self.init(try [PageBlock](from: decoder)) }
    public func encode(to encoder: Encoder) throws { try blocks.encode(to: encoder) }
}

private extension PageBlock {
    var isTable: Bool { if case .table = self { true } else { false } }
    var isCard: Bool { if case .code(let code) = self { code.chart == nil && code.live == nil } else { false } }
    var isChart: Bool { if case .code(let code) = self { code.chart != nil } else { false } }
    /// A card of the page's own: its margins (`.acpmux-tour`, `.acpmux-render-card`).
    var live: RichChart.Live? {
        guard case .code(let code) = self, let live = code.live else { return nil }
        let (over, under): (CGFloat, CGFloat) = switch code.as {
        case "tour": (4, 4)
        case "preview", "render": (0, 8)
        default: (0, 0)
        }
        // One under a call's line has its margins in its height, and none while there is nothing to draw.
        let isBare = code.as == "recovery" || code.as == "widget"
        return .init(id: live.id, height: max(isBare ? 0 : 1, live.h), over: over, under: under, isBare: isBare)
    }
    var isList: Bool { if case .list = self { true } else { false } }
    var isMath: Bool { if case .math = self { true } else { false } }
    /// Words of a prompt as typed or pasted, in no Markdown, or what stands under them; and what a search or a read found.
    var isLiteral: Bool { switch self { case .typed, .paste, .strip, .hits, .peek: true; default: false } }
    /// Words of a prompt as typed or pasted.
    var isTyped: Bool { switch self { case .typed, .paste: true; default: false } }
    /// A `<p>`: words, or a row of pictures.
    var isParagraph: Bool { switch self { case .paragraph, .pictures: true; default: false } }
    /// Its own margins in an argument, whatever it is in; none where it keeps a message's.
    var fieldMargins: (over: CGFloat, under: CGFloat) {
        switch self {
        case .paragraph, .pictures, .list, .quote: (0, 4)
        case .heading: (8, 4)
        case .rule, .table, .code, .math, .notes, .typed, .paste, .strip, .hits, .peek: (0, 0)
        }
    }
}

/// Lays one block of the message out as leaves: a pass over the tree with the room still to be given to the next leaf.
private struct PageLeaves {
    var text = RichText()
    let field: Bool

    init(field: Bool) { self.field = field }

    /// Room that stands already, and the margins still collapsing into one.
    private var fixed: CGFloat = 0, high: CGFloat = 0, low: CGFloat = 0
    /// The quotes the next leaf is in: where each one's top lies in the room over it (nil: not settled yet).
    private var bars: [(x: CGFloat, start: CGFloat?, first: Bool)] = []
    /// List items whose first leaf is still to come.
    private var marks: [(kind: RichLeaf.Mark.Kind, x: CGFloat, start: CGFloat)] = []
    /// The lists and quotes the next leaf is in.
    private var within: [RichLeaf.Box] = []

    private enum Parent { case item, quote }

    mutating func top(_ block: PageBlock, at index: Int) {
        add(block, at: "\(index)", left: 0, depth: 0, margins: (0, 0))
        close()
    }

    /// The room left over ends inside the block's box.
    private mutating func close() {
        settle()
        if fixed != 0, !text.leaves.isEmpty { text.leaves[text.leaves.count - 1].tail += fixed; fixed = 0 }
    }

    // MARK: Room

    private mutating func margin(_ room: CGFloat) { high = max(high, room); low = min(low, room) }

    private mutating func settle() {
        fixed += high + low
        high = 0
        low = 0
        for index in bars.indices where bars[index].start == nil { bars[index].start = fixed }
    }

    private mutating func room(_ points: CGFloat) { settle(); fixed += points }

    private mutating func emit(_ kind: RichLeaf.Kind, left: CGFloat, _ words: (inout RichLeaf, inout [UInt8]) -> Void = { _, _ in }) {
        settle()
        var leaf = RichLeaf(kind)
        leaf.left = left
        leaf.above = fixed
        leaf.start = text.text.count
        words(&leaf, &text.text)
        leaf.end = text.text.count
        for index in bars.indices {
            leaf.bars.append(.init(x: bars[index].x, rise: fixed - (bars[index].start ?? fixed), first: bars[index].first, last: false))
            bars[index].start = 0
            bars[index].first = false
        }
        leaf.marks = marks.map { .init($0.kind, x: $0.x, rise: fixed - $0.start) }
        leaf.within = within
        marks = []
        fixed = 0
        text.leaves.append(leaf)
    }

    // MARK: Blocks

    /// The margins of `block` in a list item or a quote, over it and under it.
    private func margins(_ block: PageBlock, in parent: Parent, depth: Int, after last: PageBlock?, before next: PageBlock?) -> (CGFloat, CGFloat) {
        if field, case let own = block.fieldMargins, own.under > 0 { return own }
        var (over, under): (CGFloat, CGFloat)
        switch block {
        case .paragraph, .pictures:
            (over, under) = (0, parent == .quote || next.map { $0.isList || $0.isMath } == true ? 0 : 12)
        case .heading(let level, _): (over, under) = [(20, 12), (15, 3.5), (15, 5), (16, 4)][max(1, min(4, level)) - 1]
        case .rule: (over, under) = (24.5, 25)
        case .quote: (over, under) = (0, 21.5)
        // A list in a list has none (`.cv-list .cv-list`), one under a paragraph of a quote 3.5.
        case .list: (over, under) = depth > 0 ? (0, 0) : (last?.isParagraph == true ? 3.5 : 0, next?.isList == true ? 0 : 6.5)
        case .table: (over, under) = (6.5, 14)
        case .code: (over, under) = block.live.map { ($0.over, $0.under) } ?? (block.isChart ? (8, 8) : (0, 19))
        case .math: (over, under) = (last?.isParagraph == true ? 12 : last?.isMath == true ? -1 : 0, 13.5)
        case .notes, .typed, .paste, .strip, .hits, .peek: (over, under) = (0, 0)
        }
        return (over, parent == .quote && next == nil ? 0 : under)
    }

    private mutating func flow(_ blocks: [PageBlock], at place: String, left: CGFloat, depth: Int, in parent: Parent) {
        for (index, block) in blocks.enumerated() {
            add(block, at: "\(place).\(index)", left: left, depth: depth,
                margins: margins(block, in: parent, depth: depth, after: index > 0 ? blocks[index - 1] : nil,
                                      before: index + 1 < blocks.count ? blocks[index + 1] : nil))
        }
    }

    /// `place`: the block's indexes from the message's top, joined by dots, as its buttons name it to the page.
    private mutating func add(_ block: PageBlock, at place: String, left: CGFloat, depth: Int, margins: (over: CGFloat, under: CGFloat)) {
        margin(margins.over)
        switch block {
        case .paragraph(let words): emit(.paragraph, left: left) { $0.runs = PageLeaves.runs(words, into: &$1) }
        case .heading(let level, let words):
            emit(.heading(max(1, min(4, level))), left: left) { [field] in
                $0.runs = PageLeaves.runs(words, into: &$1)
                $0.flat = field
            }
        case .rule: emit(.rule, left: left)
        case .quote(let blocks): quote(blocks, at: place, left: left, depth: depth)
        case .list(let first, let items): list(first, items, at: place, left: left, depth: depth)
        case .table(let table): self.table(table, at: place, left: left)
        case .code(let code):
            if let chart = code.chart { self.chart(chart, code, at: place, left: left); break }
            if let live = block.live {
                var card = RichChart(label: code.label ?? "", src: RichPicture.live(live.id), tag: code.lang, source: code.code, place: place)
                card.live = live
                emit(.chart(card), left: left)
                break
            }
            let card = RichCode(tag: code.lang, label: code.label, plain: code.open == true || code.as == "plain", diagram: code.as == "tree",
                                wraps: code.wrap, panel: code.panel == true, place: place)
            emit(.code(card), left: left) { $1 += Array(code.code.utf8) }
        case .math(let tex):
            emit(.paragraph, left: left) { leaf, text in
                text += Array(tex.utf8)
                leaf.runs = [RichRun(Equation(tex, block: true), length: tex.utf8.count)]
                leaf.isEquation = true
            }
        case .pictures(let items, _):
            let pictures = items.map(RichPicture.init)
            emit(.pictures(pictures), left: left) { $1 += Array(pictures.compactMap(\.caption).joined(separator: "\n").utf8) }
        case .notes(let notes): self.notes(notes, left: left)
        case .typed(let words): typed(words, left: left)
        case .paste(let words, let from):
            if let from {
                // `.cv-user__pasted-from`: 20 tall, 4 over the text.
                marks.append((.paste(from), left, fixed + high + low))
                room(24)
            }
            typed(PageWords([PageSpan(words)]), left: left)
        case .strip(let band):
            let strip = band.rich(over: false), picks = strip.look == .picks
            room(picks ? 4 : 6)
            emit(.strip(strip), left: left)
            if picks { text.leaves[text.leaves.count - 1].tail += 4 }
        case .hits(let hits): self.hits(hits, at: place)
        // A read's card is a patch's (its host makes it one); its code as a message has it.
        case .peek(let peek): emit(.code(RichCode(tag: "", label: nil, plain: true, place: place)), left: left) { $1 += Array(peek.code.utf8) }
        }
        margin(margins.under)
    }

    /// A chart's card, and its source while that shows: the leaf after it.
    private mutating func chart(_ chart: PageChart, _ code: PageCode, at place: String, left: CGFloat) {
        var card = RichChart(label: chart.label, src: RichPicture.sent(chart.pic), tag: code.lang, source: code.code, place: place)
        if let width = chart.w, let height = chart.h, width > 0, height > 0 { card.size = CGSize(width: width, height: height) }
        card.showsSource = chart.code == true || chart.error != nil
        card.failed = chart.error != nil
        card.tools = (chart.tools ?? []).map { RichChart.Tool(id: $0.id, label: $0.label, icon: $0.icon.map(MacAgentPaneMarks.icon)) }
        emit(.chart(card), left: left) { $1 += Self.oneLine(chart.error ?? "") }
        guard card.showsSource else { return }
        var source = RichCode(tag: code.lang, label: code.label, wraps: code.wrap, place: place)
        source.hangs = true
        emit(.code(source), left: left) { $1 += Array(code.code.utf8) }
    }

    /// A file of a search, 2 under what is over it, and its lines, each a leaf.
    private mutating func hits(_ hits: PageHits, at place: String) {
        let press = hits.opens == true ? "block:\(place):open" : nil
        room(2)
        emit(.hit(RichHit(icon: MacAgentPaneMarks.icon(hits.icon), count: hits.count.map(String.init), press: press, title: hits.path)), left: 0) { $1 += Self.oneLine(hits.t) }
        for (index, line) in hits.lines.enumerated() {
            let number = line.n.map(String.init), title = number.map { "\(hits.path):\($0)" } ?? hits.path
            emit(.hit(RichHit(number: number, press: press.map { "\($0):\(index)" }, title: title)), left: 0) { $1 += Self.oneLine(line.t) }
        }
    }

    /// Words on a line that does not wrap (`white-space: nowrap`): any room between two is one space, and there is none at the ends.
    private static func oneLine(_ words: String) -> [UInt8] {
        Array(words.utf8.split { $0 == 0x20 || (0x09 ... 0x0D).contains($0) }.joined(separator: [0x20]))
    }

    /// Words as typed (pre-wrap): a leaf for every two thousand bytes or so, each to the end of a line.
    private mutating func typed(_ words: PageWords, left: CGFloat) {
        for part in Self.parts(words) {
            let typed: RichLeaf.Typed = text.leaves.contains { $0.typed != nil } ? .goesOn : .starts
            emit(.paragraph, left: left) {
                $0.runs = PageLeaves.runs(part, into: &$1)
                $0.typed = typed
            }
        }
    }

    private static func parts(_ words: PageWords) -> [PageWords] {
        let most = 2_000
        var parts = [PageWords([])], size = 0
        func add(_ span: PageSpan) {
            parts[parts.count - 1].spans.append(span)
            size += span.t.utf8.count
        }
        for span in words.spans {
            guard span.isPlain, size + span.t.utf8.count > most else { add(span); continue }
            let bytes = Array(span.t.utf8)
            var start = 0, at = max(1, most - size)
            while at < bytes.count - 1 {
                // Not beside an empty line, whose room the end of a leaf would lose.
                guard bytes[at] == 10, bytes[at - 1] != 10, bytes[at + 1] != 10 else { at += 1; continue }
                add(PageSpan(String(decoding: bytes[start..<at], as: UTF8.self)))
                parts.append(PageWords([]))
                size = 0
                start = at + 1
                at = start + most
            }
            add(PageSpan(String(decoding: bytes[start...], as: UTF8.self)))
        }
        return parts
    }

    /// `.cv-quote`: 21 in, its bar from its first leaf's top to its last one's foot. A child's margin runs out through its
    /// ends.
    private mutating func quote(_ blocks: [PageBlock], at place: String, left: CGFloat, depth: Int) {
        let made = text.leaves.count
        bars.append((left, nil, true))
        within.append(.quote(place: place))
        let own = bars.count - 1
        flow(blocks, at: place, left: left + 21, depth: depth, in: .quote)
        within.removeLast()
        bars.removeLast()
        guard text.leaves.count > made else { return }
        if fixed != 0 { text.leaves[text.leaves.count - 1].tail += fixed; fixed = 0 }
        text.leaves[text.leaves.count - 1].bars[own].last = true
    }

    /// `.cv-list`: a column of items 12 apart, each a box its children's margins stay in.
    private mutating func list(_ first: Int?, _ items: [PageListItem], at place: String, left: CGFloat, depth: Int) {
        // A top-level list of tasks alone lines its boxes up with nested items (`.cv-tasks[data-depth="0"]`).
        let left = left + (depth == 0 && !items.isEmpty && items.allSatisfy { $0.task != nil } ? 28 : 0)
        // Numbers of three digits or more make room for themselves (`listNumberStyle`).
        let digits = first.map { String($0 + items.count - 1).count } ?? 0
        let indent: CGFloat = digits > 2 ? CGFloat(digits) * 0.6 * 14 + 1.4 * 14 : 28
        settle()
        for (index, item) in items.enumerated() {
            if index > 0 { room(12) }
            if let first { marks.append((.number("\(first + index)."), left, fixed)) }
            else if item.task == nil { marks.append((.bullet(depth), left, fixed)) }
            if let done = item.task { marks.append((.task(done: done), left, fixed)) }
            let inner = left + (item.task == nil ? indent : 22), waiting = marks.count
            within.append(.item(place: place, first: first, index: index))
            if !item.i.isEmpty {
                emit(.paragraph, left: inner) {
                    $0.runs = PageLeaves.runs(item.i, into: &$1)
                    $0.own = true
                }
            }
            flow(item.c ?? [], at: "\(place).\(index)", left: inner, depth: depth + 1, in: .item)
            // An item with nothing in it still has its mark.
            if marks.count >= waiting, waiting > 0 { emit(.paragraph, left: inner) { leaf, _ in leaf.own = true } }
            within.removeLast()
            settle()
        }
    }

    private mutating func table(_ table: PageTable, at place: String, left: CGFloat) {
        let rows = (table.head.map { [$0] } ?? []) + table.rows
        var cells: [[[RichRun]]] = [], bytes: [UInt8] = []
        for (r, row) in rows.enumerated() {
            if r > 0 { bytes.append(10) }
            cells.append(row.enumerated().map { c, words in
                if c > 0 { bytes.append(9) }
                return PageLeaves.runs(words, into: &bytes)
            })
        }
        let aligns = (table.align ?? []).map { side -> CGFloat in side == "c" ? 0.5 : side == "r" ? 1 : 0 }
        emit(.table(RichTable(header: table.head != nil, aligns: aligns, rows: cells, place: place)), left: left) { $1 += bytes }
    }

    /// `.cv-footnotes`: a line over them, then the notes 4 apart, their numbers in the 20 px before the words.
    private mutating func notes(_ notes: [PageNote], left: CGFloat) {
        for (index, note) in notes.enumerated() {
            room(index == 0 ? 11 : 4)
            marks.append((.note("\(note.n ?? index + 1)."), left, fixed))
            within.append(.item(place: "notes", first: 1, index: index))
            emit(.note(first: index == 0), left: left + 20) {
                $0.runs = PageLeaves.runs(note.i, into: &$1)
                $0.own = true
            }
            within.removeLast()
        }
    }

    // MARK: Words

    /// A picture in the middle of a line that is not one to show: by its name.
    private static func name(_ picture: PagePicture) -> PageSpan {
        let name = [picture.name, picture.alt].compactMap(\.self).first { !$0.isEmpty } ?? (picture.src.hasPrefix("data:") ? "Image" : (picture.src as NSString).lastPathComponent)
        var span = PageSpan(name, href: picture.src.hasPrefix("http") ? picture.src : nil, chip: "image", press: picture.press)
        // A copy has no words for a picture that shows.
        if picture.as == nil || picture.as == "wait" { span.copy = "" }
        return span
    }

    /// The runs of `words`, whose bytes go on the end of `text`.
    static func runs(_ words: PageWords, into text: inout [UInt8]) -> [RichRun] {
        var runs: [RichRun] = []
        func add(_ words: String, _ style: RichRun.Style, _ link: RichLink? = nil) {
            guard !words.isEmpty else { return }
            let bytes = Array(words.utf8)
            text += bytes
            if let last = runs.last, last.piece == nil, last.equation == nil, last.style == style, last.link == link { runs[runs.count - 1].length += bytes.count }
            else { runs.append(RichRun(length: bytes.count, style: style, link: link)) }
        }
        for span in words.spans {
            let style = RichRun.Style(span.f)
            if let piece = span.piece?.rich ?? span.pic.flatMap({ $0.kind == nil && $0.as == nil ? RichPiece.thumb(RichPicture($0)) : nil }) {
                runs.append(RichRun(piece))
            } else if let picture = span.pic {
                let name = name(picture)
                add(name.t, style.subtracting([.bold, .code]).union(.regular), PageChip.link(name))
            } else if let tex = span.tex {
                // A copy writes an equation by its TeX, however it was marked.
                guard !span.t.isEmpty else { continue }
                text += Array(span.t.utf8)
                runs.append(RichRun(Equation(tex, block: span.block == true), length: span.t.utf8.count))
            } else if let link = PageChip.link(span) {
                for (words, style) in PageChip.words(span, style) { add(words, style, link) }
                if let after = span.after { add(after, .quiet, link) }
            } else {
                add(span.t, style)
            }
        }
        return runs
    }
}

private extension RichRun.Style {
    /// A span's `f`.
    init(_ flags: Int?) { self.init(rawValue: UInt16(truncatingIfNeeded: (flags ?? 0) & 15)) }
}

/// How the page draws each kind of chip (`LinkChips.tsx`, `chips.css`, and each chip's own component).
private enum PageChip {
    static func link(_ span: PageSpan) -> RichLink? {
        guard span.chip != nil || span.href != nil || span.press != nil else { return nil }
        // A time is plain words with a tooltip, a link to a file no path names its own words.
        if span.chip == "time" { return nil }
        // A footnote's number goes to its note, which the app does itself.
        var link = RichLink(href: span.href, press: span.press ?? (span.chip == "note" ? "note:" + span.t : nil), icon: span.icon.map(icon), title: span.title, copy: span.copy)
        switch span.chip {
        case "path", "outside": link.look = .place
        case "elsewhere": link.look = .away
        case "ref": link.look = .reference
        case "note": link.look = .note
        case "file", "sha": link.look = .words
        case "foreign": link.look = .quiet
        case "session", "helper", "place", "annotation", "ask", "tool": link.look = .badge
        case "skill": link.look = .command
        default: link.look = .link
        }
        return link
    }

    /// The label's words by style. A chip's own label is regular text whatever is around it or written in it
    /// (`.cv-chip__label :is(.cv-code, strong) { font: inherit }`). `bold` stays with it for a copy: the words around it are.
    static func words(_ span: PageSpan, _ style: RichRun.Style) -> [(String, RichRun.Style)] {
        switch span.chip {
        case "path", "outside", "elsewhere", "web", "ref": return [(span.t, style.subtracting(.code).union(.regular))]
        case "note": return [(span.t, style.subtracting([.code, .struck]).union([.raised, .regular]))]
        case "sha", "foreign": return [(span.t, style.subtracting([.code, .struck]).union([.mono, .regular]))]
        default: return (span.l ?? []).isEmpty ? [(span.t, style)] : (span.l ?? []).map { ($0.t, style.union(.init($0.f))) }
        }
    }

    /// The icon pack's name of a page icon.
    private static func icon(_ name: String) -> String {
        switch name {
        case "github", "arxiv": MacAgentPaneMarks.icon("brand." + name)
        case _ where name.hasPrefix("agent:"): MacAgentPaneMarks.icon("task.ai")
        default: MacAgentPaneMarks.icon(name)
        }
    }
}

private extension PageSender {
    var rich: RichSender { RichSender(label, picture: pic.map(RichPicture.sent), letters: text ?? "") }
}

private extension PageBand {
    func rich(over: Bool) -> RichStrip { RichStrip(RichStrip.Look(rawValue: look) ?? .files, pieces.compactMap(\.rich), over: over) }
}

private extension PagePiece {
    var rich: RichPiece? {
        let press = self.press.map { "press:" + $0 }, badge = self.badge.map { RichBadge(src: RichPicture.sent($0.id), title: $0.title) }
        switch p {
        case "pic", "clip":
            // A frame with nothing to ask for waits: the row comes again with its id.
            var picture = RichPicture(src: id.map(RichPicture.sent) ?? "", alt: label ?? "", state: self.as == "failed" ? .load : self.as == "wait" || id == nil ? .waiting : .shown)
            if let w, let h, w > 0, h > 0 { picture.size = CGSize(width: w, height: h) }
            (picture.word, picture.press, picture.badge) = (word, press, badge)
            return p == "clip" ? .clip(picture, time: time) : .sent(picture)
        case "file":
            let icon = switch self.icon {
            case "folder": MacAgentPaneMarks.icon("folder")
            case "key": GlyphAtlas.keyFile
            case "archive": GlyphAtlas.archiveFile
            default: MacAgentPaneMarks.icon("file")
            }
            var chip = RichChip(icon: icon, head: head ?? "", tail: tail ?? "", after: after, title: title, press: press, open: open == true)
            chip.badge = badge
            return .chip(chip)
        case "pick":
            return .pick(RichPick(icon: n == nil ? MacAgentPaneMarks.icon("computeruse.click") : nil, number: n, name: head ?? "", rest: tail ?? "", label: after ?? "",
                                  press: press, open: report, less: less ?? ""))
        case "notes": return .notes(label ?? "")
        default: return nil
        }
    }
}

extension RichPicture {
    public init(_ picture: PagePicture) {
        // A clip stays a frame with its name: its player is the page's.
        let state: State = switch picture.as {
        case "wait": .waiting
        case "card": .card
        case "load": .load
        case "none": .gone
        default: picture.kind == nil ? .shown : .waiting
        }
        self.init(src: picture.id.map(Self.sent) ?? picture.src, alt: picture.alt, state: state)
        caption = picture.cap.flatMap { $0.isEmpty ? nil : $0 }
        if let w = picture.w, let h = picture.h, w > 0, h > 0 { size = CGSize(width: w, height: h) }
        name = picture.name
        note = picture.after
        word = picture.word
        press = picture.press.map { "press:" + $0 } ?? (picture.as == "load" ? "picture-load:\(picture.src)" : nil)
    }
}
