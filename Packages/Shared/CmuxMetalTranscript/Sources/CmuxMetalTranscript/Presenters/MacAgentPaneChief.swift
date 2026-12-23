import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation
import os

/// A prompt the Chief sent for the person (ChiefPromptBubble.tsx): who sent it, right over its bubble, and over that a line that opens
/// to what the Chief showed its agent with it.
extension MacAgentPanePresenter {
    // MARK: Who sent it

    /// `.cv-user__from`: 12 on 18, a 14 px disc 4 before the words, which end 4 before the bubble's edge.
    static let senderLine: CGFloat = 18
    private static let disc: CGFloat = 14

    func senderWidth(_ sender: RichSender) -> CGFloat {
        (sender.picture == nil && sender.letters.isEmpty ? 0 : Self.disc + 4) + Self.lineWidth(sender.label, caption) + 4
    }

    func sender(_ sender: RichSender, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        var left = rect.minX
        let disc = CGRect(x: left, y: rect.midY - Self.disc / 2, width: Self.disc, height: Self.disc)
        if let picture = sender.picture {
            var placed = PlacedPicture(src: picture, frame: disc, radius: Self.disc / 2, outline: TranscriptPalette.clear, sized: true)
            placed.fills = true
            drawn.pictures.append(placed)
            left += Self.disc + 4
        } else if !sender.letters.isEmpty {
            drawn.rects.append(PlacedRect(rect: disc, color: MacColor.card.index, radius: Float(Self.disc / 2)))
            let width = Self.lineWidth(sender.letters, caption)
            drawn.glyphs += ellipsized(sender.letters, font: caption, color: MacColor.muted.index, left: disc.midX - width / 2, top: disc.midY - 6, width: width + 1,
                                       line: 12, context: context).glyphs
            left += Self.disc + 4
        }
        drawn.glyphs += ellipsized(sender.label, font: caption, color: MacColor.muted.index, left: left, top: rect.minY, width: rect.maxX - 4 - left + 0.5,
                                   line: Self.senderLine, context: context).glyphs
    }

    // MARK: What it came with

    /// The card the lines of `item` are in, when it is one that shows words as they came.
    func plainCard(_ item: TranscriptItem, _ context: BlockLayoutContext) -> PlainCard? {
        if MacAgentPaneMarks.isDetails(item) { return Self.detailsCard(column(item, context)) }
        return MacAgentPaneMarks.isContext(item) ? contextCard(item, column(item, context), context) : nil
    }

    /// `.cv-user__context`: at most 70 % of the column, at its right; a line 20 tall whose words end 26 before it, where its Copy is.
    private enum Shown {
        static let share: CGFloat = 0.7, line: CGFloat = 20, copy: CGFloat = 20, after: CGFloat = 26
        /// Its text's box is 4 under the line.
        static let gap: CGFloat = 4, pad: CGFloat = 12, most: CGFloat = 320
    }

    /// Fields: `context`, the line's words, its Copy's, and the date over it.
    func contextLine(_ item: TranscriptItem, fields: [String], top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let label = fields.count > 1 ? fields[1] : "", copy = fields.count > 2 ? fields[2] : "", date = fields.count > 3 ? fields[3] : ""
        let open = MacAgentPaneMarks.isOpen(item) && context.itemLength > 0, end = col.right - Shown.after
        let left = open ? contextCard(item, col, context).left : max(col.right - (col.right - col.left) * Shown.share, end - Self.lineWidth(label, caption) - 16)
        var words = ellipsized(label, font: caption, color: MacColor.muted.index, left: 0, top: top + 1, width: end - left - 16 + 0.5, line: 18, context: context)
        let from = end - min(words.maxLineWidth, end - left - 16)
        words.glyphs = words.glyphs.map { var glyph = $0; glyph.x += Float(from); return glyph }
        let button = CGRect(x: col.right - Shown.copy, y: top, width: Shown.copy, height: Shown.copy)
        let icons = [Self.chevron(after: from - 16, gap: 0, mid: top + Shown.line / 2, open: open),
                     PlacedIcon(rect: button.insetBy(dx: 2, dy: 2), name: MacAgentPaneMarks.icon("action.copy"), color: MacColor.muted.index)]
        let controls = [openingLine(CGRect(x: left, y: top, width: col.right - left, height: Shown.line), label: label, lit: CGRect(x: left, y: top, width: end - left, height: Shown.line)),
                        iconButton(button, action: "copy", label: copy)]
        let over = date.isEmpty ? [] : dateLine(date, top: top, col: col, context: context)
        return Self.empty.with(height: top + Shown.line + (open ? Shown.gap : 0), glyphs: words.glyphs + over, icons: icons, controls: controls)
    }

    /// The text's box: as wide as its widest line, and no narrower than the line over it.
    func contextCard(_ item: TranscriptItem, _ col: Column, _ context: BlockLayoutContext) -> PlainCard {
        let most = (col.right - col.left) * Shown.share, label = MacAgentPaneMarks.fields(item).dropFirst().first ?? ""
        let width = min(most, max(contextWidth(item, most: most - 2 * Shown.pad) + 2 * Shown.pad, Self.lineWidth(label, caption) + 16 + Shown.after))
        var card = PlainCard(left: col.right - width, right: col.right, pad: Shown.pad, line: 18, ink: .muted, foot: 0)
        card.plate = .contextFill
        card.font = fixed
        card.most = Shown.most
        return card
    }

    /// How wide the widest of the item's lines is, up to `most`: each is measured once, while its row is the one that is drawn.
    private func contextWidth(_ item: TranscriptItem, most: CGFloat) -> CGFloat {
        let key = item.id + "\u{0}\(item.text.count)"
        if let known = shownWidth.withLock({ $0?.key == key ? $0?.width : nil }) { return min(known, most) }
        var widest: CGFloat = 0
        for line in item.text.split(separator: 10) where widest < Self.widestBubble { widest = max(widest, Self.lineWidth(String(decoding: line, as: UTF8.self), fixed)) }
        shownWidth.withLock { $0 = (key, widest) }
        return min(widest, most)
    }

    /// Wider than any bubble is.
    private static let widestBubble: CGFloat = 4_000
}
