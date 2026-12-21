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
/// Fields: `received`, the sender's name, the first line, the sender's tone (0 to 4, agentTones.ts), and when it came
/// (ms since 1970; optional): pointed at, the line shows the message's age at its end (``messageAge(at:now:locale:)``).
extension MacAgentPanePresenter {
    func receivedLine(_ item: TranscriptItem, fields: [String], top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let name = fields.count > 1 ? fields[1] : "", first = fields.count > 2 ? fields[2] : ""
        let tone = fields.count > 3 ? min(4, max(0, Int(fields[3]) ?? 0)) : 0
        let mid = top + 16, open = MacAgentPaneMarks.isOpen(item)
        // Pointed at, the message's age (`.cv-received__hover`'s MessageTime: 12 px muted, its end 16 in from the
        // column's; verify 558bb23 7c "18 minutes ago"). Hidden at rest but still holding its room, as `opacity: 0`.
        var age: TextLayout?
        if fields.count > 4, let at = Double(fields[4]) {
            var words = DisplayBuilder()
            words.append(Self.messageAge(at: at, now: Date().timeIntervalSince1970 * 1000), font: caption,
                         color: MacColor.muted.index)
            let laid = TextLayoutEngine.layout(words, fonts: context.fonts, left: 0, top: mid - 9, width: 100_000,
                                               lineHeight: .fixed(18), wrap: false)
            age = TextLayoutEngine.layout(words, fonts: context.fonts, left: col.right - 16 - laid.maxLineWidth, top: mid - 9,
                                          width: 100_000, lineHeight: .fixed(18), wrap: false)
        }
        let trail = age.map { $0.maxLineWidth + 8 } ?? 0
        var builder = DisplayBuilder()
        builder.append(name, font: row, color: MacColor.agentTagInk.index)
        let nameWidth = TextLayoutEngine.layout(builder, fonts: context.fonts, left: 0, top: 0, width: 100_000,
                                                lineHeight: .fixed(20), wrap: false).maxLineWidth
        let chip = CGRect(x: col.left + 19.75, y: mid - 8, width: nameWidth + 8, height: 16)
        // The first line's room: up to the chevron's, at the column's end.
        let previewLeft = chip.maxX + 7.5
        let cut = ellipsized(first, font: row, color: MacColor.muted.index, left: previewLeft, top: top + 6,
                             width: col.right - 18 - trail - previewLeft, context: context)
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
        text.glyphs += (age?.glyphs ?? []).map { glyph in
            var glyph = glyph
            glyph.revealsOnHover = true
            return glyph
        }
        let controls = [PlacedControl(rect: CGRect(x: col.left - 4, y: top + 2, width: chevron.maxX + 4 - (col.left - 4), height: 28),
                                      action: "toggle", label: shown ? "\(name) \(first)" : name, radius: 6)]
        return finish(text, height: top + 32, rects: [PlacedRect(rect: chip, color: MacColor.agentTag.index, radius: 4)],
                      icons: icons, controls: controls)
    }

    /// A message's age as the pane writes it (relativeTime.ts `messageAge`): "just now" under a minute, then whole
    /// minutes, hours and days floored ("18 minutes ago", "yesterday"), and from a week its date ("Oct 18", the year
    /// only when it is not this one). A time past `now` reads as just sent.
    public static func messageAge(at: Double, now: Double, locale: Locale = .current) -> String {
        let age = (max(0, now - at) / 1000).rounded(.down)
        if age >= 7 * 86_400 {
            let format = DateFormatter()
            format.locale = locale
            let date = Date(timeIntervalSince1970: at / 1000)
            let year = { (day: Date) in Calendar.current.component(.year, from: day) }
            let sameYear = year(date) == year(Date(timeIntervalSince1970: now / 1000))
            format.setLocalizedDateFormatFromTemplate(sameYear ? "MMMd" : "MMMdyyyy")
            return format.string(from: date)
        }
        let units: [(Calendar.Component, Double)] = [(.day, 86_400), (.hour, 3_600), (.minute, 60)]
        let words = RelativeDateTimeFormatter()
        words.locale = locale
        words.dateTimeStyle = .named
        words.unitsStyle = .full
        guard let unit = units.first(where: { age >= $0.1 }) else {
            // English only by design (Claude's wording); every other language gets the formatter's own word.
            return locale.identifier.lowercased().hasPrefix("en") ? "just now"
                : words.localizedString(from: DateComponents(second: 0))
        }
        var parts = DateComponents()
        parts.setValue(-Int(age / unit.1), for: unit.0)
        return words.localizedString(from: parts)
    }
}
