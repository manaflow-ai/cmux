import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Comments on a reply's words as the pane draws them (webviews `annotations/annotations.css`): the button on a selection
/// (`.cv-annotation-toolbar`, a popover), a comment's numbered mark (`.cv-annotation-marker`) and what it says under the pointer
/// (`.cv-annotation-preview`, a tooltip). A popover there is see-through glass over a blur; here it has the glass's colour over the
/// page's.
extension MacAgentPanePresenter {
    /// A reply. An opened message of another agent's is none: the page takes comments in its own rows alone.
    public func takesNotes(_ item: TranscriptItem) -> Bool {
        item.role == .assistant && item.kind == .text && item.leaves != nil && !MacAgentPaneMarks.isMessage(item)
    }

    public func drawn(_ part: NotePart, context: BlockLayoutContext) -> NoteCard? {
        switch part {
        case .button(let words, let hovered): button(words, hovered: hovered, context: context)
        case .mark(let number, let grown): mark(number, grown: grown, context: context)
        case .preview(let words): preview(words, context: context)
        case .tip(let words): tip(words, context: context)
        }
    }

    private func button(_ words: String, hovered: Bool, context: BlockLayoutContext) -> NoteCard {
        // 28 tall, 8 at its ends, its words 13 on 18.
        let text = ellipsized(words, font: Self.system(13, bold: false), color: MacColor.text.index, left: 8, top: 5, width: max(20, context.width - 32),
                              line: 18, context: context)
        let size = CGSize(width: text.maxLineWidth + 16, height: 28)
        return popover(size, hovered: hovered, text.glyphs, floats: true)
    }

    private func preview(_ words: String, context: BlockLayoutContext) -> NoteCard {
        let most = max(0, min(NotePlaces.previewWidest, context.width - 32))
        let text = ellipsized(words.split(whereSeparator: \.isWhitespace).joined(separator: " "), font: Self.system(14, bold: false), color: MacColor.text.index,
                              left: 8, top: 4, width: max(0, most - 16), line: 20, context: context)
        return popover(CGSize(width: min(most, text.maxLineWidth + 16), height: 32), hovered: false, text.glyphs, floats: false)
    }

    /// `.ui-title-tooltip` (desktop.css, tooltipTokens.ts): one line, 12 on 16, 4 and 8 in, cut at 320.
    private func tip(_ words: String, context: BlockLayoutContext) -> NoteCard {
        let line = words.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        let most = max(0, min(TipBoard.widest, context.width - 8))
        let text = ellipsized(line, font: Self.system(12, bold: false), color: MacColor.text.index, left: 8, top: 4, width: max(0, most - 16), line: 16, context: context)
        return popover(CGSize(width: min(most, text.maxLineWidth + 16), height: 24), hovered: false, text.glyphs, floats: false, border: 1)
    }

    /// A popover's surface, or (not `floats`) a tooltip's: the same with a smaller shadow. Light has a line on both sides of its edge and
    /// a wide faint shadow under the near one, dark a line inside it (verify/react-notes.md on 5df53f70, items 2 and 4).
    private func popover(_ size: CGSize, hovered: Bool, _ glyphs: [PlacedGlyph], floats: Bool, border: CGFloat = 0) -> NoteCard {
        let box = CGRect(origin: .zero, size: size), inner = box.insetBy(dx: border, dy: border)
        var rects = [PlacedRect(rect: box, color: MacColor.popover.index, radius: 8)]
        if hovered { rects.append(PlacedRect(rect: box, color: MacColor.popoverHover.index, radius: 8)) }
        rects.append(PlacedRect(rect: inner, color: TranscriptPalette.clear, radius: Float(8 - border), strokeWidth: 1, strokeColor: MacColor.popoverLine.index))
        rects.append(PlacedRect(rect: box.insetBy(dx: -1, dy: -1), color: TranscriptPalette.clear, radius: 9, strokeWidth: 1, strokeColor: MacColor.popoverRing.index))
        let near = floats ? NoteCard.Shadow(down: 2, blur: 6, radius: 8, color: MacColor.popoverShade.index)
            : NoteCard.Shadow(down: 1, blur: 2, radius: 8, color: MacColor.tooltipShade.index)
        let wide = NoteCard.Shadow(down: 4, blur: 14, spread: -4, radius: 4, color: MacColor.popoverDrop.index)
        return NoteCard(size: size, rects: rects, glyphs: glyphs, shadows: [wide, near])
    }

    /// 25 square, round but for its lower left corner, and over it a line of the page's around it. It grows from that corner by 8 %.
    private func mark(_ number: String, grown: CGFloat, context: BlockLayoutContext) -> NoteCard {
        let side = NotePlaces.mark, scale = 1 + 0.08 * grown
        let box = CGRect(x: 0, y: side - side * scale, width: side * scale, height: side * scale), outer = box.insetBy(dx: -scale, dy: -scale)
        var drop = PlacedRect(rect: box, color: MacColor.noteMark.index, radius: Float(box.width / 2))
        drop.foot = Float(4 * scale)
        var line = PlacedRect(rect: outer, color: TranscriptPalette.clear, radius: Float(outer.width / 2), strokeWidth: Float(scale),
                              strokeColor: ColorRole.background.rawValue)
        line.foot = Float(5 * scale)
        // Its number, 11 on a line as tall, in the middle: the baseline 18 under the pixel its layer starts on.
        let text = ellipsized(number, font: Self.strong(grown > 0.5 ? 11 * 1.08 : 11), color: MacColor.noteMarkInk.index, left: 0, top: 0, width: side * 2, line: 11,
                              context: context)
        let left = (side * scale - text.maxLineWidth) / 2, foot = side - (side - 17.5) * scale
        let glyphs = text.glyphs.map { glyph in
            var glyph = glyph
            glyph.x += Float(left)
            glyph.y = Float(foot)
            return glyph
        }
        return NoteCard(size: CGSize(width: side, height: side), rects: [drop, line], glyphs: glyphs, isLayer: true)
    }

    /// `--weight-strong`.
    private static func strong(_ size: CGFloat) -> CTFont {
        #if os(macOS)
        NSFont.systemFont(ofSize: size, weight: .bold) as CTFont
        #else
        UIFont.systemFont(ofSize: size, weight: .bold) as CTFont
        #endif
    }
}
