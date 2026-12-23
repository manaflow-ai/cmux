import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// An opened call's arguments and what came back (ToolDetail.tsx, conversation.css `.cv-tool-detail`), each a row of its own
/// under the call's line (``MacAgentPanePageRow/Kind/field``, `result`): a 24 px heading, 11/14 muted, 2 in; under it, 4
/// further, the Input card, one field per argument with a 1 px line between two, each padded 8 and 12: its key 11/14 mono
/// muted, its value 4 under that, 12/18, a value or a tree in the code face on 17. A value taller than 168 scrolls in a box of
/// that height, its foot fading out over 28 px. Then, 8 under the card, the Output heading with its Copy, always shown, and
/// the output's card (``outputTop(_:rowBottom:col:)``).
extension MacAgentPanePresenter {
    /// How far under a heading's top its card starts, and the most of a field's value that shows.
    static let detailHead: CGFloat = 28, fieldBox: CGFloat = 168
    /// What a call's result keeps under its card: the card's own room, then the cards' (`.cv-tool-output-card`,
    /// `.cv-tool-detail`). A field that ends its card keeps 8.
    static let resultRoom: CGFloat = 16

    private func detailHeading(_ words: String, top: CGFloat, col: Column, context: BlockLayoutContext) -> TextLayout {
        var builder = DisplayBuilder()
        builder.append(words, font: ageFont, color: MacColor.muted.index)
        return TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 2, top: top + 5, width: col.right - col.left - 28,
                                       lineHeight: .page(14), wrap: false)
    }

    // MARK: Around the cards

    /// A call's machine name over its cards (`.cv-mcp-call__name`): 11/14 mono muted, 2 in, and the 12 under it.
    func callName(_ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var builder = DisplayBuilder()
        builder.append(page.label, font: callFace, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 2, top: top, width: col.right - col.left - 2, lineHeight: .page(14))
        return finish(text, height: text.bottom + 12)
    }

    /// Raw under a call's cards (SentMessageLine.tsx `RawToggle`): its icon, 12/16 words and a chevron, 8 apart, muted until the
    /// pointer is on them; the cards' 8 under it.
    func rawRow(_ item: TranscriptItem, _ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let button = quietButton(page.label, icon: page.icon, gap: 8, open: MacAgentPaneMarks.isOpen(item), action: "toggle", at: CGPoint(x: col.left, y: top), context: context)
        return Self.empty.with(height: top + 24).with(button)
    }

    /// A button of 12/16 words and a 12 px chevron, `gap` apart, muted until the pointer is on them; its 16 px icon, when it has
    /// one, before them.
    func quietButton(_ words: String, icon: String = "", gap: CGFloat, open: Bool, action: String, at origin: CGPoint, context: BlockLayoutContext) -> DrawnPieces {
        let font = faces.captions.regular, width = Self.lineWidth(words, font), left = origin.x + (icon.isEmpty ? 0 : 16 + gap)
        var drawn = DrawnPieces()
        drawn.glyphs = ellipsized(words, font: font, color: MacColor.muted.index, left: left, top: origin.y, width: .infinity, line: 16, context: context).glyphs
        if !icon.isEmpty {
            drawn.icons.append(PlacedIcon(rect: CGRect(x: origin.x, y: origin.y, width: 16, height: 16), name: MacAgentPaneMarks.icon(icon), color: MacColor.muted.index))
        }
        let chevron = CGRect(x: left + width + gap, y: origin.y + 2, width: 12, height: 12)
        drawn.icons.append(PlacedIcon(rect: chevron, name: MacAgentPaneMarks.icon(open ? "disclosure.expanded" : "disclosure.collapsed"), color: MacColor.muted.index))
        drawn.controls = [PlacedControl(rect: CGRect(x: origin.x, y: origin.y, width: chevron.maxX - origin.x, height: 16), action: action, label: words,
                                        hoverInk: MacColor.text.index)]
        return drawn
    }

    // MARK: An argument

    /// A field down to its value: the card's heading and top over the first one, a line over any other, its key.
    func fieldTop(_ item: TranscriptItem, _ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let cardTop = top + (page.head.isEmpty ? 0 : Self.detailHead), width = col.right - col.left
        var builder = DisplayBuilder()
        builder.append(page.label, font: keyFont, color: MacColor.muted.index)
        var key = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 12, top: cardTop + (page.joins ? 9 : 8), width: width - 24,
                                          lineHeight: .page(14), asPage: true)
        if !page.head.isEmpty { key.glyphs += detailHeading(page.head, top: top, col: col, context: context).glyphs }
        // An argument with nothing in it ends here.
        let ends = context.itemLength == 0, foot = key.bottom + 4 + (ends ? 8 : 0)
        var rects = card(CGRect(x: col.left, y: cardTop, width: width, height: foot - cardTop), top: !page.joins, bottom: ends && !page.more)
        if page.joins { rects.append(PlacedRect(rect: CGRect(x: col.left, y: cardTop, width: width, height: 1), color: MacColor.cardRing.index)) }
        return finish(key, height: foot + (ends && !page.more ? 8 : 0), rects: rects)
    }

    /// Where a value's words run: 8 short of the card's padding when its box scrolls (``outputFrame(shell:wraps:boxed:col:)``).
    private static func fieldColumn(_ col: Column, boxed: Bool) -> Column { Column(left: col.left + 12, right: col.right - 12 - (boxed ? 8 : 0)) }

    /// One line of a value, or one leaf of a Markdown one, from its own top.
    private func fieldWords(_ block: Block, item: TranscriptItem, prose: Bool, col: Column, context: BlockLayoutContext) -> LaidBlock {
        if let leaf = item.leaf(of: block) { return rich(block, leaf, item: item, top: 0, col: col, context: context) }
        let font = prose ? caption : code
        var builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            builder.append(bytes: bytes, range, font: font, color: MacColor.text.index)
            if range.isEmpty { builder.append(" ", font: font, color: MacColor.text.index) }
        }
        builder.setTabs(every: 8 * Self.lineWidth(" ", font))
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left, top: 0, width: col.right - col.left,
                                           lineHeight: .page(prose ? 18 : 17), asPage: true)
        return finish(text, height: text.bottom)
    }

    /// A slice of the Input card with part of a value; the last keeps the field's padding, and the card's own room at its end.
    func fieldLine(_ block: Block, item: TranscriptItem, page: MacAgentPanePageRow, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let last = block.flags.contains(.lastInItem)
        var words = fieldWords(block, item: item, prose: page.prose, col: Self.fieldColumn(col, boxed: context.boxed), context: context)
        if context.boxed { words = words.fading() }
        let foot = words.height + (last ? 8 : 0)
        return words.with(height: foot + (last && !page.more ? 8 : 0),
                          under: card(CGRect(x: col.left, y: 0, width: col.right - col.left, height: foot), top: false, bottom: last && !page.more))
    }

    func fieldRule(_ page: MacAgentPanePageRow, col: Column) -> ScrollBoxRule {
        var rule = ScrollBoxRule(height: Double(Self.fieldBox))
        rule.left = Double(col.left + 12)
        rule.right = Double(col.right - 12)
        rule.fadeBottom = 28
        rule.foot = page.more ? 8 : 16
        rule.bar = ScrollBoxRule.Bar(width: 4, right: 2, ends: 2, least: 4, timing: .page, color: MacColor.outputThumb.index)
        return rule
    }

    /// Whether a value is taller than its box, laid out as wide as the field has room.
    func fieldOverflows(_ item: TranscriptItem, _ page: MacAgentPanePageRow, lines: Int, context: BlockLayoutContext) -> Bool {
        // Ten lines are, and more than any nine hold.
        if item.leaves == nil, lines > 9 || item.text.count > 9_000 { return true }
        let col = Self.fieldColumn(column(context.width), boxed: false), most = Self.fieldBox + 0.5
        if let leaves = item.leaves { return richHeight(item, leaves, col: col, most: most, context: context) > most }
        var height: CGFloat = 0, from = 0
        for line in item.text.split(separator: 10, omittingEmptySubsequences: false).prefix(lines) {
            let block = Block(item: 0, kind: .toolLine, flags: [], start: Int32(from), end: Int32(from + line.count))
            height += fieldWords(block, item: item, prose: page.prose, col: col, context: context).height
            if height > most { return true }
            from += line.count + 1
        }
        return false
    }

    /// The height of a field's or a result's part before it is laid out.
    func estimateDetail(_ block: Block, item: TranscriptItem, page: MacAgentPanePageRow, context: BlockLayoutContext) -> Double {
        let last = block.flags.contains(.lastInItem), col = column(context.width)
        if block.kind == .toolHeader {
            let head = page.head.isEmpty ? 0 : Double(Self.detailHead)
            if page.kind == .result { return head + (last ? 6 : 8) }
            return head + (page.joins ? 27 : 26) + (last ? page.more ? 8 : 16 : 0)
        }
        if page.kind == .result, let leaf = item.leaf(of: block) { return estimateOutput(leaf, block, item: item, context: context) }
        let foot = !last ? 0 : page.kind == .result ? 8 + outputFoot(item) : page.more ? 8 : 16
        if let leaf = item.leaf(of: block) { return foot + estimate(leaf, block, item: item, width: col.right - col.left - 24, context: context) }
        let wraps = page.kind == .field || page.wraps != false
        let room = Double(col.right - col.left) - (page.kind == .result && page.wraps != nil ? 88 : 24)
        let rows = wraps ? TextLayoutEngine.estimatedLines(bytes: Int(block.end - block.start), newlines: 0, columns: Int(max(20, room / (page.prose ? 6.3 : 7.23)))) : 1
        return foot + Double(rows) * (page.kind == .field && !page.prose ? 17 : 18)
    }

    // MARK: What came back

    /// A result down to its first line: its heading, Copy at its end, and the top of the output's card.
    func resultTop(_ item: TranscriptItem, _ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let heading = detailHeading(page.head, top: top, col: col, context: context)
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        if !page.word.isEmpty {
            let button = CGRect(x: col.right - 24, y: top, width: 24, height: 24)
            icons.append(PlacedIcon(rect: button.insetBy(dx: 5, dy: 5), name: MacAgentPaneMarks.icon("action.copy"), color: MacColor.codeActions.index))
            controls.append(PlacedControl(rect: button, action: "copy", label: page.word, radius: 6, hover: MacColor.controlHover.index,
                                          pressed: MacColor.controlPressed.index))
        }
        // A hook that let nothing through has a heading alone.
        guard context.itemLength > 0 || item.leaves != nil else { return finish(heading, height: top + 34, icons: icons, controls: controls) }
        let output = outputTop(item, rowBottom: top + Self.detailHead - 4, col: col)
        if let button = output.button {
            icons.append(button.icon)
            controls.append(button.control)
        }
        return finish(heading, height: output.height, rects: output.rects, icons: icons, controls: controls)
    }
}
