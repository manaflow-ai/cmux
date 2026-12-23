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
        }
    }

    private func button(_ words: String, hovered: Bool, context: BlockLayoutContext) -> NoteCard {
        // 28 tall, 8 at its ends, its words 13 on 18.
        let text = ellipsized(words, font: Self.system(13, bold: false), color: MacColor.text.index, left: 8, top: 5, width: max(20, context.width - 32),
                              line: 18, context: context)
        let size = CGSize(width: text.maxLineWidth + 16, height: 28)
        return popover(size, hovered: hovered, text.glyphs, shadow: (2, 6, 8, MacColor.popoverShade.index))
    }

    private func preview(_ words: String, context: BlockLayoutContext) -> NoteCard {
        let most = max(0, min(NotePlaces.previewWidest, context.width - 32))
        let text = ellipsized(words.split(whereSeparator: \.isWhitespace).joined(separator: " "), font: Self.system(14, bold: false), color: MacColor.text.index,
                              left: 8, top: 4, width: max(0, most - 16), line: 20, context: context)
        return popover(CGSize(width: min(most, text.maxLineWidth + 16), height: 32), hovered: false, text.glyphs, shadow: (1, 2, 8, MacColor.tooltipShade.index))
    }

    private func popover(_ size: CGSize, hovered: Bool, _ glyphs: [PlacedGlyph], shadow: (CGFloat, CGFloat, CGFloat, ColorIndex)) -> NoteCard {
        let box = CGRect(origin: .zero, size: size)
        var rects = [PlacedRect(rect: box, color: MacColor.popover.index, radius: 8)]
        if hovered { rects.append(PlacedRect(rect: box, color: MacColor.popoverHover.index, radius: 8)) }
        rects.append(PlacedRect(rect: box, color: TranscriptPalette.clear, radius: 8, strokeWidth: 0.5, strokeColor: MacColor.popoverLine.index))
        return NoteCard(size: size, rects: rects, glyphs: glyphs, shadow: shadow)
    }

    /// 25 square, round but for its lower left corner, with a line of the page's around it. It grows from that corner by 8 %.
    private func mark(_ number: String, grown: CGFloat, context: BlockLayoutContext) -> NoteCard {
        let side = NotePlaces.mark, scale = 1 + 0.08 * grown
        func drop(_ line: CGFloat, _ color: ColorIndex) -> [PlacedRect] {
            let box = CGRect(x: -line, y: side - side * scale - line, width: side * scale + 2 * line, height: side * scale + 2 * line), half = box.width / 2
            return [PlacedRect(rect: box, color: color, radius: Float(half)),
                    PlacedRect(rect: CGRect(x: box.minX, y: box.midY, width: half, height: half), color: color, radius: Float(4 * scale + line), corners: 8)]
        }
        // Its number, 11 on a line as tall, in the middle.
        let text = ellipsized(number, font: Self.strong(grown > 0.5 ? 11 * 1.08 : 11), color: MacColor.noteMarkInk.index, left: 0, top: 0, width: side * 2, line: 11,
                              context: context)
        let middle = CGPoint(x: side * scale / 2, y: side - side * scale / 2)
        let glyphs = text.glyphs.map { glyph in
            var glyph = glyph
            glyph.x += Float(middle.x - text.maxLineWidth / 2)
            glyph.y += Float(middle.y - 5.5)
            return glyph
        }
        return NoteCard(size: CGSize(width: side, height: side), rects: drop(1, ColorRole.background.rawValue) + drop(0, MacColor.noteMark.index), glyphs: glyphs)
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
