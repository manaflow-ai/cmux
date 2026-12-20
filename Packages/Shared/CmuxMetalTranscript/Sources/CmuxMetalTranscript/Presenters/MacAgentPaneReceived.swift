import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// Another agent's message (a `[cmux agent message]` prompt) as the pane draws it shut (IncomingMessageCard.tsx,
/// AgentMessageRow.tsx, AgentTag.css): one 32 px tool-row line, the sender's mark in its tone, its name in a chip,
/// the message's first line muted and cut with an ellipsis, then a chevron; the whole line opens the message.
/// Measured off the React pane at 1x (cold-real): the 14 px mark 1 in, the chip 19.75 in, 16 tall at radius 4 with 4
/// at its sides, the first line 7.5 after it, the chevron's ink 8 after what ends the line. A first line narrower
/// than 24 is not drawn (AgentMessageRow `MIN_PREVIEW_PX`). Copy reads the line as a sentence, "name first line".
///
/// Fields: `received`, the sender's name, the first line, the sender's tone (0 to 4, agentTones.ts).
extension MacAgentPanePresenter {
    func receivedLine(_ item: TranscriptItem, fields: [String], top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let name = fields.count > 1 ? fields[1] : "", first = fields.count > 2 ? fields[2] : ""
        let tone = fields.count > 3 ? min(4, max(0, Int(fields[3]) ?? 0)) : 0
        let mid = top + 16, open = MacAgentPaneMarks.isOpen(item)
        var builder = DisplayBuilder()
        builder.append(name, font: row, color: MacColor.agentTagInk.index)
        let nameWidth = TextLayoutEngine.layout(builder, fonts: context.fonts, left: 0, top: 0, width: 100_000,
                                                lineHeight: .fixed(20), wrap: false).maxLineWidth
        let chip = CGRect(x: col.left + 19.75, y: mid - 8, width: nameWidth + 8, height: 16)
        // The first line's room: up to the chevron's, at the column's end.
        let previewLeft = chip.maxX + 7.5
        let cut = ellipsized(first, font: row, color: MacColor.muted.index, left: previewLeft, top: top + 6,
                             width: col.right - 18 - previewLeft, context: context)
        let shown = !first.isEmpty && cut.maxLineWidth >= 24
        if shown { builder.append(" " + cut.string.string, font: row, color: MacColor.muted.index) }
        // One run, so the line copies as one sentence; the first line moves over to its place after the chip.
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: chip.minX + 4, top: top + 6, width: 100_000,
                                           lineHeight: .fixed(20), wrap: false)
        let space = text.maxLineWidth - nameWidth - (shown ? cut.maxLineWidth : 0)
        for index in text.glyphs.indices where CGFloat(text.glyphs[index].x) >= chip.minX + 4 + nameWidth {
            text.glyphs[index].x += Float(previewLeft - (chip.minX + 4 + nameWidth + space))
        }
        let end = shown ? previewLeft + cut.maxLineWidth : chip.maxX
        let chevron = CGRect(x: end + 5.5, y: mid - 5, width: 10, height: 10)
        // React draws the mark at 14 px on a label line (Icon `row`: the 24 grid cropped to `2.5 2.5 19 19`); the
        // atlas draws the whole grid, so the same ink is 14 × 24 / 19 px.
        let glyph: CGFloat = 14 * 24 / 19
        let icons = [
            PlacedIcon(rect: CGRect(x: col.left + 8 - glyph / 2, y: mid - glyph / 2, width: glyph, height: glyph),
                       name: MacAgentPaneMarks.icon("task.ai"), color: MacColor.tone0.index + UInt8(tone)),
            PlacedIcon(rect: chevron, name: MacAgentPaneMarks.icon(open ? "disclosure.expanded" : "disclosure.collapsed"),
                       color: MacColor.muted.index),
        ]
        let controls = [PlacedControl(rect: CGRect(x: col.left - 4, y: top + 2, width: chevron.maxX + 4 - (col.left - 4), height: 28),
                                      action: "toggle", label: shown ? "\(name) \(first)" : name, radius: 6)]
        return finish(text, height: top + 32, rects: [PlacedRect(rect: chip, color: MacColor.agentTag.index, radius: 4)],
                      icons: icons, controls: controls)
    }
}
