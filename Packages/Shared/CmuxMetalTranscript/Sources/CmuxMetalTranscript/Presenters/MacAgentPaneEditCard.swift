import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// A finished turn's edited file (the Mac mapping's `Edited <file>` card, measured off the React pane at 2x): 64 px
/// across the column, 16 under the reply, fill and 1 px ring at radius 10; a 40 px icon box 12 in; the title and
/// the line counts beside it; Undo and a chevron at the right.
///
/// The head fits the card's own width as cardFit.css lays out every card with text and trailing buttons: wide, the
/// title and Undo share the line; under 360 Undo moves to its own line under the title, at its start (the head grows
/// to 96, the box and chevron centred in it); under 260 Undo shrinks to its glyph. The title never runs under a
/// button: it ends in an ellipsis (`.acpmux-edited-base`, `text-overflow: ellipsis`).
extension MacAgentPanePresenter {
    /// How the head lays out for a card `width` wide (cardFit.css's container widths).
    enum EditFit { case wide, stacked, glyph }

    static func editFit(_ width: CGFloat) -> EditFit { width < 260 ? .glyph : width < 360 ? .stacked : .wide }

    /// The head's height: 64, or 96 with Undo on its own line (12 + the 40 px words + 4 + a 28 px button + 12).
    static func editHead(_ width: CGFloat) -> CGFloat { editFit(width) == .wide ? 64 : 96 }

    func editCard(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let width = col.right - col.left, fit = Self.editFit(width), head = Self.editHead(width)
        // Opened, the card goes on under its head: its file row (MacAgentPaneDiff), then its lines' blocks, the last of
        // which closes it; a file the reader folded closes under its row.
        // Its files are rows of their own under it (``fileCard(_:top:col:context:)``) while its flags hold `j`.
        let joined = Self.editFlags(item).contains("j")
        let open = MacAgentPaneMarks.isOpen(item), folded = Self.editFlags(item).contains("f")
        let file = open && !joined ? editFileRow(item, top: top, head: head, col: col, context: context) : nil
        let closes = !open || !joined && (folded || context.itemLength == 0)
        let outer = CGRect(x: col.left, y: top, width: width, height: (file?.height ?? top + head) - top)
        let inner = CGRect(x: col.left + 1, y: top + 1, width: outer.width - 2, height: outer.height - (closes ? 2 : 1))
        var rects = [PlacedRect(rect: outer, color: MacColor.cardRing.index, radius: 10, corners: closes ? 15 : 3),
                     PlacedRect(rect: inner, color: MacColor.editCard.index, radius: 9, corners: closes ? 15 : 3)]
        // All of the head opens the card, and has a wash under what it says while the pointer is on it (turnChanges.css
        // `.acpmux-edited-head[data-interactive]:hover`); on Undo it has none.
        let alone = closes && file == nil
        var wash = PlacedRect(rect: CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: head - (alone ? 2 : 1)), color: MacColor.controlHover.index,
                              radius: 9, corners: alone ? 15 : 3)
        wash.pointed = (.control(0), true)
        rects.append(wash)
        rects += file?.rects ?? []
        let mid = top + head / 2
        let box = CGRect(x: col.left + 11.5, y: mid - 20, width: 40, height: 40)
        rects.append(PlacedRect(rect: box, color: MacColor.editBox.index, radius: 8))
        // The words sit at the head's top (12 in), Undo beside them while wide, else on the line under them. A card that says
        // no counts has its title 9 lower, centred with the empty line under it (`.acpmux-edited-title`).
        let parts = MacAgentPaneMarks.title(item).split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        let counted = parts.dropFirst().prefix(2).contains { !$0.isEmpty }
        let wordsTop = top + (counted ? 12 : 21), textLeft = box.maxX + 12.5
        var undo = DisplayBuilder()
        // The page's own word for it, or `-` where the card has no Undo (a turn undone, or that cannot be).
        let undoWords = Self.editUndo(item) ?? "Undo", undoes = undoWords != "-"
        // `font: inherit` (EditedFilesCard.css): the card's regular weight at the reading size, never bold.
        undo.append(undoWords, font: body, color: MacColor.text.index)
        let undoWidth = !undoes ? -30 : fit == .glyph ? -5 : TextLayoutEngine.layout(undo, fonts: context.fonts, left: 0, top: 0, width: 200,
                                                                     lineHeight: .page(20), wrap: false).maxLineWidth
        // The button: 6 in, the label, 5, the 14 px glyph, 5 (a glyph alone: 6, the glyph, 6). On its own line its
        // label starts 8 in from the title's (measured off the React pane at 1x, verify 7ca739aa diff-narrow-dark).
        let button = CGRect(x: fit == .wide ? col.right - 78.5 - undoWidth : textLeft + 2,
                            y: fit == .wide ? mid - 14 : top + 56, width: undoWidth + 30, height: 28)
        // The mapping's title: `Edited <file>`, then the added and removed counts, unit-separated.
        let wordsRight = fit == .wide ? button.minX - 12 : col.right - 44.5
        var text = ellipsized(MacAgentPaneMarks.title(parts[0]), font: body, color: MacColor.text.index, left: textLeft,
                              top: wordsTop, width: wordsRight - textLeft, context: context)
        let titleWidth = text.maxLineWidth
        var counts = DisplayBuilder()
        counts.append(parts.count > 1 ? parts[1] : "", font: body, color: MacColor.editAdd.index)
        counts.append(parts.count > 2 ? " " + parts[2] : "", font: body, color: MacColor.editDelete.index)
        var countLine = TextLayoutEngine.layout(counts, fonts: context.fonts, left: textLeft, top: wordsTop + 22,
                                                width: 200, lineHeight: .page(18), wrap: false)
        let undoLine = fit == .glyph || !undoes ? nil : TextLayoutEngine.layout(undo, fonts: context.fonts, left: button.minX + 6,
                                                                     top: button.minY + 4, width: 200, lineHeight: .page(20), wrap: false)
        // Closed, they give way under the pointer to what a press on the head does (`.acpmux-edited-hover-label`).
        let views = open ? "" : Self.editField(item, 8) ?? ""
        if !views.isEmpty {
            var words = DisplayBuilder()
            words.append(views, font: body, color: MacColor.muted.index)
            let label = TextLayoutEngine.layout(words, fonts: context.fonts, left: textLeft, top: wordsTop + 22, width: 100_000, lineHeight: .page(18), wrap: false)
            for index in countLine.glyphs.indices { countLine.glyphs[index].swap = .goes }
            countLine.glyphs += label.glyphs.map { glyph in
                var glyph = glyph
                glyph.swap = .comes
                return glyph
            }
        }
        text.glyphs += countLine.glyphs + (undoLine?.glyphs ?? []) + (file?.glyphs ?? [])
        var icons = [
            // `.acpmux-edited-icon > svg`: 24 px (`--ds-space-5`), muted.
            PlacedIcon(rect: CGRect(x: box.midX - 12, y: box.midY - 12, width: 24, height: 24), name: MacAgentPaneMarks.icon("diff.file"),
                       color: MacColor.muted.index),
            PlacedIcon(rect: CGRect(x: col.right - 30.5, y: mid - 8, width: 16, height: 16),
                       name: MacAgentPaneMarks.icon(open ? "disclosure.folded" : "disclosure.expanded"), color: MacColor.muted.index),
        ]
        if undoes {
            icons.append(PlacedIcon(rect: CGRect(x: button.maxX - 19, y: button.midY - 7, width: 14, height: 14),
                                    name: MacAgentPaneMarks.icon("action.undo"), color: MacColor.text.index))
        }
        // Its disclosure (EditedFilesCard.tsx: the whole head, whose chevron lights), and over it Undo (UndoButton; a glyph alone
        // keeps its name).
        var controls = [openingLine(CGRect(x: col.left, y: top, width: width, height: head), label: Self.counted(parts), lit: icons[1].rect)]
        controls[0].swaps = true
        if undoes {
            let press = PlacedControl(rect: button, action: "undo", label: undoWords, radius: corner(on: 28), hover: MacColor.controlHover.index,
                                      pressed: MacColor.controlPressed.index)
            controls.append(fit == .glyph ? press.named() : press)
        }
        // Its line is the file's name, cut to the card; the pointer's rest on it brings up all of its path.
        let path = Self.editPath(item)
        let named = path.isEmpty ? [] : [PlacedTip(rect: CGRect(x: textLeft, y: wordsTop, width: titleWidth, height: 20), words: path)]
        return finish(text, height: file?.height ?? top + head, rects: rects, icons: icons + (file?.icons ?? []),
                      controls: controls + (file?.controls ?? []), tips: named + (file?.tips ?? []))
    }

    /// What VoiceOver calls an edit's disclosure: its name and the lines added and removed, which copy leaves out of its text.
    static func counted(_ parts: [String]) -> String { parts.prefix(3).filter { !$0.isEmpty }.joined(separator: " ") }

    /// `string` on one line from (`left`, `top`), cut to `width` with a trailing ellipsis when it is longer (CSS
    /// `text-overflow: ellipsis`: the most characters that fit with the `…`).
    func ellipsized(_ string: String, font: CTFont, color: ColorIndex, left: CGFloat, top: CGFloat, width: CGFloat,
                    line: CGFloat = 20, context: BlockLayoutContext) -> TextLayout {
        func laid(_ text: String) -> TextLayout {
            var builder = DisplayBuilder()
            builder.append(text, font: font, color: color)
            return TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: 100_000,
                                           lineHeight: .page(line), wrap: false)
        }
        let whole = laid(string)
        guard whole.maxLineWidth > width else { return whole }
        let characters = Array(string)
        var low = 0, high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if laid(String(characters[..<middle]) + "\u{2026}").maxLineWidth <= width { low = middle } else { high = middle - 1 }
        }
        return laid(String(characters[..<low]).trimmingCharacters(in: .whitespaces) + "\u{2026}")
    }
}
