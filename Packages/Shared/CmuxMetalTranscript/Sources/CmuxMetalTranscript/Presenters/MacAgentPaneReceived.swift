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
/// Then, of a sender whose name opens its chat, what that button is called (AgentTag.css `button.cv-agent-tag.is-open`). Then
/// the words of the button at the line's end, before the age and shown with it (`.cv-received__reply`), and its action.
extension MacAgentPanePresenter {
    func receivedLine(_ item: TranscriptItem, fields: [String], top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let name = fields.count > 1 ? fields[1] : "", first = fields.count > 2 ? fields[2] : ""
        let tone = fields.count > 3 ? min(4, max(0, Int(fields[3]) ?? 0)) : 0
        let mid = top + 16, open = MacAgentPaneMarks.isOpen(item)
        // Pointed at, the message's age (`.cv-received__hover`'s MessageTime, `.cv-user__time`: `--text-caption`, 11 px
        // muted; "50 minutes ago" is 80 px of ink on both, 87 at the 12 px it had; its end 16 in from the column's;
        // verify 558bb23 7c "18 minutes ago"). Hidden at rest but still holding its room, as `opacity: 0`.
        var age: TextLayout?, changesAt: Double?
        if fields.count > 4, let at = Double(fields[4]) {
            // The page's label clock (clock.ts `clockTime`): the wall clock's minute, laid out again at the next
            // minute the words change (``nextMessageAge(at:now:)``), so a line pointed at hours later reads its age
            // then, not the one it had when first drawn (verify 627660d: "4 hours ago" at 5 h 3 min).
            let minute = (context.now / 60_000).rounded(.down) * 60_000
            changesAt = Self.nextMessageAge(at: at, now: minute)
            var words = DisplayBuilder()
            words.append(Self.messageAge(at: at, now: minute), font: timeFont, color: MacColor.muted.index)
            let laid = TextLayoutEngine.layout(words, fonts: context.fonts, left: 0, top: mid - 9, width: 100_000,
                                               lineHeight: .page(18), wrap: false)
            age = TextLayoutEngine.layout(words, fonts: context.fonts, left: col.right - 16 - laid.maxLineWidth, top: mid - 9,
                                          width: 100_000, lineHeight: .page(18), wrap: false)
        }
        var trail = age.map { $0.maxLineWidth + 8 } ?? 0
        // The caption's 12 on 16, 8 after what is before it; the age's box has 2 before its words.
        var reply: TextLayout?, replyAt = CGRect.zero
        if fields.count > 7, !fields[6].isEmpty {
            var words = DisplayBuilder()
            words.append(fields[6], font: caption, color: MacColor.muted.index)
            let width = Self.lineWidth(fields[6], caption)
            replyAt = CGRect(x: col.right - 16 - (age.map { $0.maxLineWidth + 2 } ?? 0) - width, y: mid - 8, width: width, height: 16)
            reply = TextLayoutEngine.layout(words, fonts: context.fonts, left: replyAt.minX, top: replyAt.minY, width: 100_000, lineHeight: .page(16), wrap: false)
            trail += width + 10
        }
        var builder = DisplayBuilder()
        builder.append(name, font: row, color: MacColor.agentTagInk.index)
        let nameWidth = TextLayoutEngine.layout(builder, fonts: context.fonts, left: 0, top: 0, width: 100_000,
                                                lineHeight: .page(20), wrap: false).maxLineWidth
        let chip = CGRect(x: col.left + 19.75, y: mid - 8, width: nameWidth + 8, height: 16)
        // The first line's room: up to the chevron's, at the column's end.
        let previewLeft = chip.maxX + 7.5
        let cut = ellipsized(first, font: row, color: MacColor.muted.index, left: previewLeft, top: top + 6,
                             width: col.right - 18 - trail - previewLeft, context: context)
        let shown = !first.isEmpty && cut.maxLineWidth >= 24
        if shown { builder.append(" " + cut.string.string, font: row, color: MacColor.muted.index) }
        // One run, so the line copies as one sentence; the first line moves over to its place after the chip.
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: chip.minX + 4, top: top + 6, width: 100_000,
                                           lineHeight: .page(20), wrap: false)
        let space = text.maxLineWidth - nameWidth - (shown ? cut.maxLineWidth : 0)
        for index in text.glyphs.indices where CGFloat(text.glyphs[index].x) >= chip.minX + 4 + nameWidth {
            text.glyphs[index].x += Float(previewLeft - (chip.minX + 4 + nameWidth + space))
        }
        let end = shown ? previewLeft + cut.maxLineWidth : chip.maxX
        let chevron = Self.chevron(after: end, mid: mid, open: open)
        // At 14 px on a label line (Icon `row`: the pack's 24 grid cropped to `2.5 2.5 19 19`).
        let glyph: CGFloat = 14
        let icons = [
            PlacedIcon(rect: CGRect(x: col.left + 8 - glyph / 2, y: mid - glyph / 2, width: glyph, height: glyph),
                       name: MacPackIcon("task.ai", row: true).atlasName, color: MacColor.tone0.index + UInt8(tone)),
            chevron,
        ]
        text.glyphs += ((reply?.glyphs ?? []) + (age?.glyphs ?? [])).map { glyph in
            var glyph = glyph
            glyph.revealsOnHover = true
            return glyph
        }
        var controls = [PlacedControl(rect: CGRect(x: col.left - 4, y: top + 2, width: chevron.rect.maxX + 4 - (col.left - 4), height: 28),
                                      action: "toggle", label: shown ? "\(name) \(first)" : name, radius: 6)]
        var plates = [PlacedRect(rect: chip, color: MacColor.agentTag.index, radius: 4)], anchors: [PlacedAnchor] = []
        if fields.count > 5, !fields[5].isEmpty {
            plates = opensChat(chip, control: controls.count)
            anchors.append(PlacedAnchor(on: .control(controls.count), rect: chip))
            var opens = PlacedControl(rect: chip, action: "sender", label: fields[5], radius: plates[0].radius, hoverInk: MacColor.text.index)
            opens.isAlone = true
            controls.append(opens)
        }
        if reply != nil { controls.append(PlacedControl(rect: replyAt, action: fields[7], label: fields[6], hoverInk: MacColor.text.index)) }
        return finish(text, height: top + 32, rects: plates, icons: icons, controls: controls, changesAt: changesAt, anchors: anchors)
    }

    /// A name that opens a chat: the name's chip with a button's corners, or under the pointer a stronger one with a ring inside its edge.
    private func opensChat(_ chip: CGRect, control: Int) -> [PlacedRect] {
        let round = corner(on: chip.height)
        var rest = PlacedRect(rect: chip, color: MacColor.agentTag.index, radius: round)
        var lit = PlacedRect(rect: chip, color: MacColor.senderHover.index, radius: round)
        var ring = PlacedRect(rect: chip, color: TranscriptPalette.clear, radius: round, strokeWidth: 1, strokeColor: MacColor.senderRing.index)
        rest.pointed = (.control(control), false)
        lit.pointed = (.control(control), true)
        ring.pointed = (.control(control), true)
        return [rest, lit, ring]
    }

    /// The first wall-clock minute at which ``messageAge(at:now:locale:)`` reads otherwise (relativeTime.ts
    /// `nextMessageAge`): the next whole unit, or the day it turns a date; once a date, the new year (when its year
    /// shows), never for an earlier year's. At least a minute on.
    public static func nextMessageAge(at: Double, now: Double, calendar: Calendar = .current) -> Double {
        guard at.isFinite else { return .infinity }
        let age = max(0, now - at), week = 7 * 86_400_000.0
        if age >= week {
            let year = { (ms: Double) in calendar.component(.year, from: Date(timeIntervalSince1970: ms / 1000)) }
            let (target, current) = (year(at), year(now))
            guard target >= current else { return .infinity }
            let start = calendar.date(from: DateComponents(year: target == current ? current + 1 : target, month: 1, day: 1))
            return start.map { $0.timeIntervalSince1970 * 1000 } ?? .infinity
        }
        let size = ([86_400.0, 3_600, 60].first { age >= $0 * 1000 } ?? 60) * 1000
        let change = min(at + ((age / size).rounded(.down) + 1) * size, at + week)
        return max(now + 60_000, (change / 60_000).rounded(.up) * 60_000)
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
