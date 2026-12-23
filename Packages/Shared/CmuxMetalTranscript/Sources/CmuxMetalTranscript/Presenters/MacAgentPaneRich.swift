import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// A reply drawn from the page's own parsed Markdown (``PageReply``): each leaf at the place the page's rules gave it, its words
/// and chips as the page draws them (``RichWords``). No Markdown is read here.
extension MacAgentPanePresenter {
    /// The faces of each kind of leaf (`conversation.css` `.cv-md`, `.cv-h1` to `.cv-h4`, `.cv-table`, `.cv-footnotes`).
    final class RichFaces: Sendable {
        let prose: MacFaces, table: MacFaces, notes: MacFaces, headings: [MacFaces]
        /// A picture's caption and the words in its frame (`--text-detail`).
        let captions: MacFaces
        /// A chart's bar.
        let bar: MacFaces
        /// A quote's words in a prompt.
        let quiet: MacFaces

        init(in families: [String]) {
            prose = MacFaces(14, line: 22.75, code: 13, in: families)
            table = MacFaces(12.25, line: MacAgentPaneTable.line, code: 11.375, in: families, figures: true)
            notes = MacFaces(12.5, line: 19, code: 13, in: families, ink: .muted)
            headings = [(21, 28), (17.5, 24), (15.75, 22), (14, 22.75)].map { MacFaces($0.0, line: $0.1, code: 13, in: families, heavy: true) }
            captions = MacFaces(12, line: 16, code: 11, in: families)
            bar = MacFaces(11, line: 22.75, code: 11, in: families)
            quiet = MacFaces(14, line: 22.75, code: 13, in: families, ink: .muted)
        }
    }

    /// Lays out `block`, a leaf or a line of its code card, from `top` in `col`. In a prompt a quote's words are muted.
    func rich(_ block: Block, _ leaf: RichLeaf, item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        // A leaf's room over it is its first block's, the room under it its last one's.
        let opens = block.kind != .codeLine || block.flags.contains(.firstInGroup), closes = block.kind != .codeLine || block.flags.contains(.lastInGroup)
        let y = top + (opens ? leaf.above : 0), left = col.left + leaf.left, width = max(20, col.right - left)
        let laid: LaidBlock
        switch leaf.kind {
        case .code:
            laid = codeLine(block, item: item, top: y, col: Column(left: left, right: col.right), context: context, after: 0)
        case .rule:
            laid = LaidBlock(height: y + 1, glyphs: [], rects: [PlacedRect(rect: CGRect(x: left, y: y, width: width, height: 1), color: MacColor.rule.index)],
                             lines: [], text: "", links: [], linkRanges: [], imageFrame: nil)
        case .table(let table):
            laid = item.text.withUnsafeBufferPointer { bytes in
                richTable(table, bytes, from: Int(block.start), key: block.extra, top: y, left: left, width: width, asked: item.role == .user, context: context)
            }
        case .pictures(let pictures): laid = richPictures(pictures, y: y, left: left, width: width, context: context)
        case .chart(let chart): laid = self.chart(chart, Self.words(of: block, in: item), y: y, left: left, width: width, context: context)
        case .strip(let strip): laid = self.strip(strip, top: y, left: left, width: width, context: context)
        // A search's row draws its own (``foundLine(_:item:col:context:)``).
        case .hit: laid = Self.empty
        case .paragraph, .heading, .note:
            laid = item.text.withUnsafeBufferPointer { richWords(leaf, $0, from: Int(block.start), y: y, left: left, width: width, asked: item.role == .user, context: context) }
        }
        let foot = laid.height
        var under: [PlacedRect] = []
        for bar in leaf.bars {
            // From the quote's top, or on from the leaf before, to its foot or the leaf after.
            let from = opens ? y - bar.rise : 0, first = opens && bar.first, last = closes && bar.last
            under.append(PlacedRect(rect: CGRect(x: col.left + bar.x, y: from, width: 3.5, height: foot - from),
                                    color: (item.role == .user ? MacColor.askedBar : .strongRule).index,
                                    radius: first || last ? 2 : 0, corners: (first ? 3 : 0) | (last ? 12 : 0)))
        }
        let height = foot + (closes ? leaf.tail : 0)
        guard opens, !leaf.marks.isEmpty else { return laid.with(height: height, under: under) }
        let marks = richMarks(leaf, y: y, left: col.left, width: col.right - col.left, context: context)
        return laid.with(height: height, under: under + marks.rects, glyphs: marks.glyphs, icons: marks.icons)
    }

    /// A paragraph, a heading, a list item's words or a note.
    private func richWords(_ leaf: RichLeaf, _ bytes: UnsafeBufferPointer<UInt8>, from start: Int, y: CGFloat, left: CGFloat, width: CGFloat,
                           asked: Bool, context: BlockLayoutContext) -> LaidBlock {
        let faces = asked && !leaf.bars.isEmpty && leaf.kind == .paragraph ? self.faces.quiet : richFaces(leaf)
        // Typed, an empty line is one.
        guard leaf.end > leaf.start || !leaf.pieces.isEmpty else { return Self.empty.with(height: y + (leaf.typed == nil ? 0 : faces.line)) }
        var words = RichWords(faces, equations: context.equations) { self.pieceBox($0, width: width, context: context) }
        // Between the leaves around it their gaps are its room.
        if leaf.isEquation { words.margin = 0 }
        words.asked = asked
        words.append(leaf.runs[...], bytes, from: start, heavy: faces.heavy)
        let style = words.codeStyle, breaks = PageLineBreaks(words.builder.string), text = TypesetText(words.builder, inlineCode: style, breaks: breaks)
        let laid = TextLayoutEngine.layout(text, range: NSRange(location: 0, length: text.length), fonts: context.fonts, left: left, top: y, width: width,
                                           lineHeight: .page(faces.line), inlineCode: style, breaks: breaks, strut: faces.own)
        var rects: [PlacedRect] = [], controls: [PlacedControl] = []
        words.decorate(laid.lines, into: &rects, controls: &controls)
        var equations = words.equations(laid.boxes, right: left + width, fonts: context.fonts)
        let sideways = wide(laid, words.alone, equations.glyphs.count, left: left, width: width)
        if sideways?.shared != nil { equations.glyphs.sort { $0.x < $1.x } }
        let block = finish(laid, height: laid.bottom, rects: rects, controls: controls, sideways: sideways, plain: true).with(equations)
        guard !words.pieces.isEmpty else { return block }
        var drawn = DrawnPieces()
        for (index, rect) in laid.boxes { if let piece = words.pieces[index] { draw(piece, in: rect, context: context, into: &drawn) } }
        return block.with(drawn)
    }

    /// The box an equation with a line of its own scrolls in when it is wider than `width` (`overflow-x: auto`); its scrollbar is
    /// the system's, over its foot.
    private func wide(_ laid: TextLayout, _ alone: Set<Int>, _ glyphs: Int, left: CGFloat, width: CGFloat) -> SidewaysBox? {
        guard !alone.isEmpty, let widest = laid.boxes.filter({ alone.contains($0.index) }).max(by: { $0.rect.width < $1.rect.width }), widest.rect.width > width + 0.5 else { return nil }
        let pad = InlineRoom.Box.pad
        var thumb = SidewaysBox.Thumb(lane: 13, border: 3, least: 26, timing: .overlay)
        thumb.color = MacColor.overlayThumb.index
        // Beside words of its own block it alone scrolls: they are drawn first, and nothing of them is in the box.
        let shared = laid.glyphs.isEmpty ? nil : laid.glyphs.count..<laid.glyphs.count + glyphs
        return SidewaysBox(rect: CGRect(x: left, y: widest.rect.minY - pad, width: width, height: widest.rect.height + 2 * pad), content: widest.rect.width,
                           key: Int32(clamping: widest.index), edges: .cut, thumb: thumb, shared: shared)
    }

    /// How wide `leaves` run unwrapped, up to `most`: a prompt's bubble is as wide as its longest line (CSS shrink-to-fit).
    func richWidth(_ leaves: [RichLeaf], _ text: [UInt8], most: CGFloat, context: BlockLayoutContext) -> CGFloat {
        text.withUnsafeBufferPointer { bytes in
            var widest: CGFloat = 0
            for leaf in leaves {
                guard widest < most else { return most }
                switch leaf.kind {
                case .rule: break
                // A table, a code card and pictures take the room there is.
                case .table, .pictures, .chart, .hit: return most
                case .strip(let strip): if !strip.over { widest = max(widest, leaf.left + stripWidth(strip, width: most - leaf.left, context: context)) }
                case .code:
                    for line in bytes[leaf.start..<min(leaf.end, bytes.count)].split(separator: 10) {
                        widest = max(widest, leaf.left + codeWidth(UnsafeBufferPointer(rebasing: line), tab: 2) + 34)
                    }
                case .paragraph, .heading, .note:
                    let faces = richFaces(leaf)
                    var words = RichWords(faces, equations: context.equations) { self.pieceBox($0, width: most - leaf.left, context: context) }
                    words.append(leaf.runs[...], bytes, from: leaf.start, heavy: faces.heavy)
                    let laid = TextLayoutEngine.layout(words.builder, fonts: context.fonts, left: 0, top: 0, width: most, lineHeight: .page(faces.line), wrap: false,
                                                       inlineCode: words.codeStyle, asPage: true)
                    widest = max(widest, leaf.left + laid.maxLineWidth)
                }
            }
            return min(most, ceil(widest))
        }
    }

    /// How tall the leaves of `item` are in `col`, but no taller than `most`: past that nothing more is laid out.
    func richHeight(_ item: TranscriptItem, _ leaves: some Sequence<RichLeaf>, col: Column, most: CGFloat, context: BlockLayoutContext) -> CGFloat {
        var height: CGFloat = 0
        for leaf in leaves {
            guard height <= most else { break }
            var one = item, block = Block(item: 0, kind: .paragraph, flags: [], start: Int32(leaf.start), end: Int32(leaf.end))
            one.leaves = [leaf]
            switch leaf.kind {
            case .paragraph, .heading, .note: height += rich(block, leaf, item: one, top: 0, col: col, context: context).height
            case .code:
                let more = item.text[leaf.start..<min(leaf.end, item.text.count)].reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
                (block.kind, block.flags) = (.codeLine, [.firstInGroup, .lastInGroup])
                height += CGFloat(more) * 20 + CGFloat(estimate(leaf, block, item: one, width: col.right - col.left, context: context))
            case .rule, .table, .pictures, .chart, .strip, .hit: height += CGFloat(estimate(leaf, block, item: one, width: col.right - col.left, context: context))
            }
        }
        return height
    }

    func richFaces(_ leaf: RichLeaf) -> MacFaces {
        switch leaf.kind {
        case .heading(let level): faces.headings[leaf.flat ? 3 : max(1, min(4, level)) - 1]
        case .note: faces.notes
        case .table: faces.table
        case .paragraph, .rule, .code, .pictures, .chart, .strip, .hit: faces.prose
        }
    }

    /// What stands before an item's words, by its own top (`.cv-li::before`, `.cv-task`, `.cv-footnotes`).
    private func richMarks(_ leaf: RichLeaf, y: CGFloat, left: CGFloat, width: CGFloat, context: BlockLayoutContext)
        -> (rects: [PlacedRect], glyphs: [PlacedGlyph], icons: [PlacedIcon]) {
        var rects: [PlacedRect] = [], glyphs: [PlacedGlyph] = [], icons: [PlacedIcon] = []
        func number(_ text: String, _ font: CTFont, _ ink: MacColor, at x: CGFloat, top: CGFloat, line: CGFloat) {
            var words = DisplayBuilder()
            words.append(text, font: font, color: ink.index)
            glyphs += TextLayoutEngine.layout(words, fonts: context.fonts, left: x, top: top, width: 200, lineHeight: .page(line), wrap: false).glyphs
        }
        for mark in leaf.marks {
            let x = left + mark.x, top = y - mark.rise
            switch mark.kind {
            case .bullet(let depth):
                let dot = CGRect(x: x + 10, y: top + 9, width: 5, height: 5)
                switch depth % 3 {
                case 0: rects.append(PlacedRect(rect: dot, color: MacColor.text.index, radius: 2.5))
                case 1: rects.append(PlacedRect(rect: dot, color: TranscriptPalette.clear, radius: 2.5, strokeWidth: 1, strokeColor: MacColor.text.index))
                default: rects.append(PlacedRect(rect: dot, color: MacColor.text.index))
                }
            case .number(let text): number(text, faces.prose.bold, .text, at: x + 7, top: top, line: faces.prose.line)
            case .task(let done):
                let box = CGRect(x: x + 0.5, y: top + 4.8, width: 14, height: 14)
                if done {
                    rects.append(PlacedRect(rect: box, color: MacColor.text.index, radius: 3.92))
                    icons.append(PlacedIcon(rect: box.insetBy(dx: 1.95, dy: 1.95), name: GlyphAtlas.tick, color: ColorRole.background.rawValue))
                } else {
                    rects.append(PlacedRect(rect: box, color: MacColor.taskFill.index, radius: 3.92, strokeWidth: 1, strokeColor: MacColor.taskLine.index))
                }
            case .paste(let from):
                // `.cv-user__pasted-from`: a 12 px glyph, 4, then the words.
                icons.append(PlacedIcon(rect: CGRect(x: x, y: top + 4, width: 12, height: 12), name: MacAgentPaneMarks.icon("agent.bot"), color: MacColor.muted.index))
                let room = left + width - x - 16
                glyphs += ellipsized(from, font: faces.captions.regular, color: MacColor.muted.index, left: x + 16, top: top, width: room, line: 20, context: context).glyphs
            case .note(let text):
                // "1. " ends where the words start; the section's line lies over its first note.
                let room = Self.lineWidth(text + " ", faces.notes.regular)
                number(text, faces.notes.regular, .muted, at: x + 20 - room, top: top, line: faces.notes.line)
                if case .note(first: true) = leaf.kind {
                    rects.append(PlacedRect(rect: CGRect(x: x, y: top - 11, width: width - mark.x, height: 1), color: MacColor.notesRule.index))
                }
            }
        }
        return (rects, glyphs, icons)
    }

    private func richTable(_ table: RichTable, _ bytes: UnsafeBufferPointer<UInt8>, from start: Int, key: Int32, top: CGFloat, left: CGFloat, width: CGFloat,
                           asked: Bool, context: BlockLayoutContext) -> LaidBlock {
        var words = RichWords(faces.table, equations: context.equations), cells: [[NSRange]] = [], at = start
        words.asked = asked
        for (r, row) in table.rows.enumerated() {
            if r > 0 { words.plain("\n"); at += 1 }
            cells.append(row.enumerated().map { c, runs in
                if c > 0 { words.plain("\t"); at += 1 }
                let begins = words.builder.utf16Length
                words.append(runs[...], bytes, from: at, heavy: table.header && r == 0 || c == 0)
                at += runs.reduce(0) { $0 + $1.length }
                return NSRange(location: begins, length: words.builder.utf16Length - begins)
            })
        }
        let laid = MacAgentPaneTable(font: faces.table.regular, inlineCode: words.codeStyle, fonts: context.fonts)
            .layout(words.builder, cells: cells, header: table.header, aligns: table.aligns, left: left, width: width, top: top, key: key)
        var rects = laid.rects, controls: [PlacedControl] = [], icons = laid.icons
        words.decorate(laid.lines, into: &rects, controls: &controls)
        // `.cv-table-tools`: Open table and Copy in its corner, over the first row's room, while the pointer is on it.
        let box = laid.box
        for (index, tool) in [("action.copy", "copy", "Copy table"), ("view.expand", "panel", "Open table")].enumerated() {
            let button = CGRect(x: box.maxX - 26 - 24 * CGFloat(index), y: box.minY + 4, width: 24, height: 24)
            icons.append(PlacedIcon(rect: button.insetBy(dx: 5, dy: 5), name: MacAgentPaneMarks.icon(tool.0), color: MacColor.tableTools.index, revealsOnHover: true))
            controls.append(PlacedControl(rect: button, action: "block:\(table.place):\(tool.1)", label: tool.2, radius: 6,
                                          hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index).named())
        }
        // First, the table's own box: the pointer is on the table while it is in it (`viewport.card(at:)`).
        return LaidBlock(height: laid.bottom, glyphs: laid.glyphs, rects: [PlacedRect(rect: box, color: TranscriptPalette.clear)] + rects, icons: icons,
                         lines: laid.lines, text: laid.text, links: laid.links, linkRanges: laid.linkRanges, imageFrame: nil, controls: controls,
                         sideways: laid.sideways).with(words.equations(laid.boxes, right: left + width, fonts: context.fonts))
    }

    /// A leaf's height before it is laid out.
    func estimate(_ leaf: RichLeaf, _ block: Block, item: TranscriptItem, width: CGFloat, context: BlockLayoutContext) -> Double {
        let faces = richFaces(leaf), room = Double(leaf.above + leaf.tail)
        switch leaf.kind {
        case .code(let code):
            let line = code.diagram ? 13.8 : 20.0
            return line + (block.flags.contains(.firstInGroup) ? Double(leaf.above) + (code.label == nil ? 13 : 45.5) : 0)
                + (block.flags.contains(.lastInGroup) ? Double(leaf.tail) + 13 : 0)
        case .rule: return room + 1
        case .pictures(let pictures): return room + Double(picturesHeight(pictures, width: max(20, width - leaf.left), context: context).height)
        case .chart(let chart): return room + Double(chartBox(chart, Self.words(of: block, in: item), width: max(20, width - leaf.left), context: context).height)
        case .hit(let hit): return room + Double(Found.height(hit))
        case .strip(let strip): return room + Double(stripRows(strip, width: max(20, width - leaf.left), context: context).size.height)
        case .table(let table): return room + Double(table.rows.count) * 41 - (table.header ? 4.25 : 0)
        case .paragraph, .heading, .note:
            let pieces = leaf.pieces.map { pieceBox($0, width: width - leaf.left, context: context) }
            // As if they stood together, on lines of their own.
            let boxes = pieces.isEmpty ? 0 : Double(pieces.map(\.height).max() ?? 0) * Double(max(1, (pieces.map(\.width).reduce(0, +) / max(1, width - leaf.left)).rounded(.up)))
            guard leaf.end > leaf.start else { return room + max(boxes, leaf.typed == nil ? 0 : Double(faces.line)) }
            if leaf.isEquation, let equation = leaf.runs[0].equation, let known = context.equations[equation] {
                return room + Double((known.up + known.down) * faces.size + 2 * InlineRoom.Box.pad)
            }
            // An average letter of the reading face at its size (7.4 px at 14).
            let columns = Int(max(8, Double(width - leaf.left) / (0.529 * Double(faces.size))))
            return room + boxes + Double(TextLayoutEngine.estimatedLines(bytes: Int(block.end - block.start), newlines: TextLayoutEngine.newlines(in: block, item: item),
                                                                 columns: columns)) * Double(faces.line)
        }
    }
}
