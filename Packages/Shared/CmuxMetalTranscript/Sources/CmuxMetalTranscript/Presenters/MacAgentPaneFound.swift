import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// What a file search found (FileResultCard.tsx `SearchCard`, FileResultCard.css `.cv-filematches`), a row of its own under the
/// call's line (``MacAgentPanePageRow/Kind/found``): the counts, then each file and under it the lines found there, their numbers in
/// the column of the file's icon. A long one shows its first rows, going clear at the foot, with Show all under them.
extension MacAgentPanePresenter {
    enum Found {
        /// The counts' line, and the room over each file and over the row at the end.
        static let counts: CGFloat = 14, gap: CGFloat = 2
        static let file: CGFloat = 24, line: CGFloat = 20
        /// How far the words' line is under the middle of a file's row: in one 15 tall in the middle of 24, half a pixel goes down.
        static let drop: CGFloat = 1
        /// The icon's box, which a line's number is as wide as at least, and the room after it.
        static let icon: CGFloat = 16, after: CGFloat = 8
        /// Show all's row, what goes clear over it, and the card's own room under everything.
        static let more: CGFloat = 24, fade: CGFloat = 32, below: CGFloat = 8

        static func height(_ hit: RichHit) -> CGFloat { hit.isFile ? file : line }
    }

    func foundTop(_ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var builder = DisplayBuilder()
        builder.append(page.label, font: ageFont, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left, top: top, width: col.right - col.left, lineHeight: .page(Found.counts), wrap: false)
        return finish(text, height: top + (page.label.isEmpty ? 0 : Found.counts))
    }

    /// A file, or a line of one.
    func foundLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        guard let leaf = item.leaf(of: block), case .hit(let hit) = leaf.kind else { return Self.empty }
        let row = CGRect(x: col.left, y: leaf.above, width: col.right - col.left, height: Found.height(hit))
        var drawn = DrawnPieces(), left = row.minX + Found.icon + Found.after, right = row.maxX
        let top = row.midY - 10 + (hit.isFile ? Found.drop : 0)
        func put(_ words: String, _ font: CTFont, x: CGFloat) {
            drawn.glyphs += ellipsized(words, font: font, color: MacColor.muted.index, left: x, top: top, width: .infinity, context: context).glyphs
        }
        if let icon = hit.icon {
            drawn.icons.append(PlacedIcon(rect: CGRect(x: row.minX, y: row.midY - Found.icon / 2, width: Found.icon, height: Found.icon), name: icon, color: MacColor.muted.index))
        } else if let number = hit.number {
            let width = Self.lineWidth(number, code)
            put(number, code, x: row.minX + max(0, Found.icon - width))
            left = row.minX + max(Found.icon, width) + Found.after
        }
        let count = hit.count.map { Self.lineWidth($0, ageFont) } ?? 0
        if count > 0 { right -= Found.after + count }
        // No column is a thousand letters wide: the rest of such a line is not laid out.
        let words = String(decoding: item.text[min(Int(block.start), item.text.count)..<min(Int(block.end), item.text.count)].prefix(4_000), as: UTF8.self).prefix(1_000)
        let text = ellipsized(String(words), font: hit.isFile ? caption : code, color: (hit.isFile ? MacColor.text : .codeText).index,
                              left: left, top: top, width: max(0, right - left), context: context)
        if let words = hit.count { put(words, ageFont, x: min(right, left + text.maxLineWidth) + Found.after) }
        if let press = hit.press {
            drawn.controls.append(PlacedControl(rect: row, action: press, label: hit.title, radius: corner(on: row.height), hover: MacColor.controlHover.index, pressed: MacColor.controlHover.index).named())
        }
        var foot = row.maxY
        if block.flags.contains(.lastInItem) {
            if let fold = item.fold {
                let more = moreRow(fold, action: "unfold", in: CGRect(x: col.left, y: foot + Found.gap, width: row.width, height: Found.more), left: col.left, line: 16, context: context)
                drawn.glyphs += more.glyphs
                drawn.controls += more.controls
                foot += Found.gap + Found.more
            }
            foot += Found.below
        }
        return finish(text, height: foot).with(drawn)
    }

    /// The words that open what is cut short, or close it (ExpandRow.tsx, `.cv-expand-row`): 12 px and muted from `left` on a `line` px
    /// line, `over` under the top of `row`, all of which is their target. Under the pointer they alone go to full ink, on a tint 2 px over and
    /// under them.
    func moreRow(_ fold: RichFold, action: String, in row: CGRect, left: CGFloat, line: CGFloat, over: CGFloat = 6, context: BlockLayoutContext) -> DrawnPieces {
        let font = faces.captions.regular, label = fold.open ? fold.less : fold.more, width = ceil(Self.lineWidth(label, font))
        var drawn = DrawnPieces()
        drawn.glyphs = ellipsized(label, font: font, color: MacColor.muted.index, left: left, top: row.minY + over, width: width + 1, line: line, context: context).glyphs
        var control = PlacedControl(rect: row, action: action, label: label, radius: 4, hover: MacColor.controlHover.index, pressed: MacColor.controlHover.index,
                                    hoverInk: MacColor.text.index)
        control.plate = CGRect(x: left - 8, y: row.minY + over - 2, width: width + 16, height: line + 4)
        drawn.controls = [control]
        return drawn
    }

    /// The box a long search's rows are cut to: its first rows, a file and a line being one each.
    func foundBox(_ item: TranscriptItem, _ page: MacAgentPanePageRow, context: BlockLayoutContext) -> ScrollBoxRule? {
        guard let fold = item.fold, !fold.open, let rows = fold.rows else { return nil }
        let shown = (item.leaves ?? []).prefix(rows).reduce(page.label.isEmpty ? 0 : Found.counts) { height, leaf in
            guard case .hit(let hit) = leaf.kind else { return height }
            return height + leaf.above + Found.height(hit)
        }
        var rule = ScrollBoxRule(height: Double(shown)), plain = item
        let title = MacAgentPaneMarks.split(item.title)
        plain.title = title.title
        rule.head = Double(room(over: plain, title, context))
        rule.foot = Double(Found.gap + Found.more + Found.below)
        rule.fadeBottom = Double(Found.fade)
        rule.fadesAll = true
        rule.still = true
        return rule
    }

    func estimateFound(_ block: Block, item: TranscriptItem, page: MacAgentPanePageRow, context: BlockLayoutContext) -> Double {
        guard let leaf = item.leaf(of: block), case .hit(let hit) = leaf.kind else { return page.label.isEmpty ? 0 : Double(Found.counts) }
        let foot = !block.flags.contains(.lastInItem) ? 0 : Found.below + (item.fold == nil ? 0 : Found.gap + Found.more)
        return Double(leaf.above + Found.height(hit) + foot)
    }
}
