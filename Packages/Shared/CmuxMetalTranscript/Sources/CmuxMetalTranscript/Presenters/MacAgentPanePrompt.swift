import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation

/// A prompt: its bubble, what it was sent with over that, and the fold of a long one (UserBubble.tsx, PromptText.tsx).
extension MacAgentPanePresenter {
    private enum Bubble {
        /// Its padding, and the most of the column it takes with it.
        static let pad = CGSize(width: 16, height: 10), share: CGFloat = 0.7
        /// A folded prompt's lines (`COLLAPSED_PROMPT_LINES`), and the row under them: 4 over a label 24 tall.
        static let lines: CGFloat = 20, more: CGFloat = 28
        /// A browser's smallest unit: words as wide as the bubble's room are one line of it.
        static let hair: CGFloat = 1 / 64
    }

    /// A row that is only room, where its first rectangle says (``TranscriptItem/isRoom``).
    static func room(_ place: CGRect, under glyphs: [PlacedGlyph] = []) -> LaidBlock {
        LaidBlock(height: place.maxY, glyphs: glyphs, rects: [PlacedRect(rect: place, color: TranscriptPalette.clear)], lines: [], text: "",
                  links: [], linkRanges: [], imageFrame: nil)
    }

    /// The bubble (cc:392-435): right-aligned, at most 70 % of the column, padding 10/16, radius 12, the text at 14 % over the
    /// page, plain text (pre-wrap). A prompt of several blocks draws one bubble across them.
    func prompt(_ block: Block, item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let leaf = item.leaf(of: block), date = block.flags.contains(.firstInItem) ? dateLine(item, top: top, col: col, context: context) : []
        if item.isRoom {
            let width = (col.right - col.left) * Bubble.share
            return Self.room(CGRect(x: col.right - width, y: top, width: width, height: item.imageSize.height), under: date)
        }
        if let leaf, case .strip(let strip) = leaf.kind, strip.over {
            let laid = band(strip, top: top, col: col, context: context)
            let whole = laid.with(height: laid.height + leaf.tail, glyphs: date)
            // Sent with no words, it has no bubble.
            guard block.flags.contains(.lastInItem) else { return whole }
            return offering(whole, item, bubble: CGRect(x: col.right, y: top, width: 0, height: whole.height - top), context: context)
        }
        let first = block.flags.contains(.firstInItem) || leaf?.opens == true, last = block.flags.contains(.lastInItem)
        let maxText = Self.mostWords(col)
        var textWidth = maxText
        if let whole = context.itemText, let leaves = context.itemLeaves {
            textWidth = richWidth(leaves, whole, most: maxText, context: context)
        } else if let whole = context.itemText {
            var all = DisplayBuilder()
            whole.withUnsafeBufferPointer { all.append(bytes: $0, 0..<$0.count, font: body, color: MacColor.text.index) }
            // CSS shrink-to-fit: the bubble is as wide as its longest unwrapped line, up to its 70 % share; a prompt
            // that wraps fills the share (its widest wrapped line is narrower than the bubble).
            textWidth = min(maxText, ceil(TextLayoutEngine.layout(all, fonts: context.fonts, left: 0, top: 0, width: maxText,
                                                                  lineHeight: prose, wrap: false, asPage: true).maxLineWidth))
        }
        let left = col.right - textWidth - 2 * Bubble.pad.width, words = left + Bubble.pad.width
        // 10 above and below a 22.75 line: the React bubble's 43 px for one line (measured at 2x).
        let over: CGFloat = first ? Bubble.pad.height : 0, under: CGFloat = last ? Bubble.pad.height : 0
        func bubble(to bottom: CGFloat) -> PlacedRect {
            let corners: UInt8 = (first ? 3 : 0) | (last ? 12 : 0)
            return PlacedRect(rect: CGRect(x: left, y: top, width: textWidth + 2 * Bubble.pad.width, height: bottom - top), color: MacColor.bubble.index,
                              radius: corners == 0 ? 0 : 12, corners: corners)
        }
        func offers(_ laid: LaidBlock) -> LaidBlock { last ? offering(laid, item, bubble: bubble(to: laid.height).rect, context: context) : laid }
        if let leaf {
            // Read by the page already (`cv-user__markdown`, or words as typed): its own blocks in the bubble.
            var laid = rich(block, leaf, item: item, top: top + over, col: Column(left: words, right: words + textWidth + Bubble.hair), context: context)
            guard let fold = item.fold, context.boxed, !leaf.isUnder else {
                return offers(laid.with(height: laid.height + under, under: [bubble(to: laid.height + under)], glyphs: date))
            }
            if !fold.open { laid = laid.fading() }
            guard last || leaf.endsWords && (block.kind != .codeLine || block.flags.contains(.lastInGroup)) else {
                return laid.with(height: laid.height, under: [bubble(to: laid.height)], glyphs: date)
            }
            // All of the bubble's foot is the row's target.
            let row = moreRow(fold, action: "toggle", in: CGRect(x: left, y: laid.height, width: textWidth + 2 * Bubble.pad.width, height: Bubble.more + under),
                              left: words, line: 20, context: context)
            let bottom = laid.height + Bubble.more + under
            return offers(laid.with(height: bottom, under: [bubble(to: bottom)], glyphs: date + row.glyphs, controls: row.controls))
        }
        var builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            // A prompt not written in Markdown is the text as typed (PromptText.tsx `cv-user__typed`).
            if block.flags.contains(.literal) {
                builder.append(bytes: bytes, range, font: body, color: MacColor.text.index)
            } else {
                InlineMarkdown.append(bytes, range, style: markdownStyle, color: MacColor.text.index, into: &builder)
            }
        }
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: words, top: top + over,
                                           width: textWidth + Bubble.hair, lineHeight: prose, inlineCode: inlineCodeStyle, asPage: true)
        // A blank line between blocks of the prompt's text (pre-wrap); none between lines of one list or fence.
        let joined = block.kind == .codeLine || block.kind == .listItem || block.kind == .table
        let bottom = text.bottom + (last ? under : (joined ? 0 : 22.75))
        text.glyphs += date
        return offers(finish(text, height: bottom, rects: [bubble(to: bottom)]))
    }

    private static func mostWords(_ col: Column) -> CGFloat { (col.right - col.left) * Bubble.share - 2 * Bubble.pad.width }

    // MARK: Fold

    /// Show all, Show less and Raw stand under what they turn. A prompt's count from the bubble, under the row's room: its Show more
    /// is its Show less at the same place, and the words grow up from it.
    public func foot(of item: TranscriptItem, under action: String, context: BlockLayoutContext) -> Double? {
        switch action {
        case "unfold", "source": return 0
        case "toggle" where item.role == .user && item.fold != nil:
            return head(of: item, context: context)
        default: return nil
        }
    }

    /// Whether a prompt's words are taller than a folded one shows.
    func promptOverflows(_ item: TranscriptItem, context: BlockLayoutContext) -> Bool {
        // Twenty lines of the narrowest letters are shorter than this.
        guard let leaves = item.leaves else { return false }
        guard item.text.count <= 4_000 else { return true }
        let most = Self.mostWords(column(context.width)), limit = shownLines(item) + 1
        let width = richWidth(leaves, item.text, most: most, context: context)
        return richHeight(item, leaves.filter { !$0.isOver && !$0.isUnder }, col: Column(left: 0, right: width + Bubble.hair), most: limit, context: context) > limit
    }

    /// How tall what shows of a folded prompt is.
    private func shownLines(_ item: TranscriptItem) -> CGFloat { (item.fold?.lines.map { CGFloat($0) } ?? Bubble.lines) * faces.prose.line }

    /// The box a long prompt's words are cut to, the last line going clear.
    func promptBox(_ item: TranscriptItem, context: BlockLayoutContext) -> ScrollBoxRule? {
        guard let fold = item.fold, !fold.open, context.boxed else { return nil }
        var rule = ScrollBoxRule(height: Double(shownLines(item)))
        var plain = item
        let title = MacAgentPaneMarks.split(item.title)
        plain.title = title.title
        // What stands over the bubble is no part of the box, and has the row's own room then.
        rule.head = Double(Bubble.pad.height) + (item.leaves?.first?.isOver == true ? 0 : Double(room(over: plain, title, context)))
        rule.foot = Double(Bubble.more + (item.leaves?.last?.isUnder == true ? 0 : Bubble.pad.height))
        rule.fadeBottom = Double(faces.prose.line)
        rule.still = true
        return rule
    }

    // MARK: Over the bubble

    /// `.cv-user__images`, `.cv-user__files`, `.cv-user__inline-strip`: a row at the bubble's right edge, no wider than one. The
    /// last keeps its pictures' room outside it.
    private func band(_ strip: RichStrip, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let out: CGFloat = strip.look == .placed ? 4 : 0
        // `.cv-user__from`: as wide as the column if its words are.
        let width = (col.right - col.left) * (strip.look == .sender ? 1 : Bubble.share) + 2 * out
        return self.strip(strip, top: top, left: col.right + out - width, width: width, context: context)
    }
}
