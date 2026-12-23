import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// What a prompt and a turn's footer offer (``RowOffer``): 24 px buttons side by side around 16 px glyphs, in a line 28 tall whose
/// whole height takes the pointer, and when the message was sent (MessageActions.tsx, conversation.css `.cv-user__actions`,
/// `.cv-message-footer-row`). A prompt's line is in the middle of the gap under its bubble, or beside it where two prompts
/// follow each other; a footer that draws nothing at rest has its own over the gap under it. Neither takes room.
extension MacAgentPanePresenter {
    static let offerLine: CGFloat = 28

    /// `laid`, the last block of prompt `item`, with what it offers. `bubble`: the bubble's sides, and its bottom.
    func offering(_ laid: LaidBlock, _ item: TranscriptItem, bubble: CGRect, context: BlockLayoutContext) -> LaidBlock {
        guard let offer = item.offer, !offer.buttons.isEmpty || offer.at != nil else { return laid }
        let right: CGFloat, top: CGFloat, drop: CGFloat
        switch offer.place {
        case .line: return laid
        // Its last glyph ends on the bubble's edge.
        case .under(let under): (right, top, drop) = (bubble.maxX + 4, bubble.maxY + CGFloat(under), CGFloat(under))
        case .beside: (right, top, drop) = (bubble.minX - 8, bubble.maxY - 5.375 - Self.offerLine, 0)
        }
        let last = offer.before.isEmpty ? 0 : Self.lineWidth(offer.before, ageFont) + 8
        let left = right - last - offer.buttons.reduce(0) { $0 + Self.width($1) }
        let buttons = Self.buttons(offer.buttons, left: left, top: top, rests: false)
        let time = offer.at.map { sentTime($0, end: left - 2, top: top, context: context) }
        // Its words keep the room of an hour's longest, so nothing moves as they change.
        let widest = max(time?.width ?? 0, Self.lineWidth(Self.messageAge(at: 0, now: 59 * 60_000), timeFont))
        let line = CGRect(x: left - (time == nil ? 0 : widest + 4), y: top, width: right - left + (time == nil ? 0 : widest + 4), height: Self.offerLine)
        var reach = [line]
        if case .under = offer.place {
            // The way there: under all of the bubble as far as the line goes, and over all of the line (`.cv-user__bubble::after`,
            // `.cv-user__actions::before`).
            let over = max(4, 4 + drop)
            reach += [CGRect(x: bubble.minX, y: bubble.maxY - 2, width: bubble.width + 4, height: 2 + drop + Self.offerLine + min(0, drop)),
                      CGRect(x: line.minX - 4, y: top - over, width: line.width + 8, height: over)]
        }
        return laid.with(height: laid.height, glyphs: time?.glyphs ?? [], icons: buttons.icons, controls: buttons.controls,
                         changesAt: time?.changesAt, reach: reach, tips: time.map { [$0.tip] } ?? [])
    }

    private static func width(_ button: RowOffer.Button) -> CGFloat { button.icon.hasPrefix("disclosure.") ? 16 : 24 }

    /// `buttons` from `left` on, their line's top at `top`. `rests`: they show without the pointer.
    static func buttons(_ buttons: [RowOffer.Button], left: CGFloat, top: CGFloat, rests: Bool) -> (icons: [PlacedIcon], controls: [PlacedControl]) {
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = [], x = left
        for button in buttons {
            let width = width(button), narrow = width < 24, glyph: CGFloat = narrow ? 12 : 16
            let square = CGRect(x: x, y: top + 2, width: width, height: 24)
            var icon = PlacedIcon(rect: CGRect(x: square.minX + (narrow ? 0 : 4), y: square.midY - glyph / 2, width: glyph, height: glyph),
                                  name: MacPackIcon(button.icon, solid: button.isOn).atlasName, color: MacColor.muted.index)
            (icon.isOffered, icon.isDim) = (!rests, button.isOff)
            var control = PlacedControl(rect: CGRect(x: x, y: top, width: width, height: offerLine), action: button.id, label: button.label, radius: Float(min(9, width / 2)),
                                        hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index, hoverInk: MacColor.text.index)
            (control.plate, control.isOff) = (square, button.isOff)
            (control.tip, control.help) = (button.tip.isEmpty ? button.label : button.tip, button.help)
            if button.isOff, !button.tip.isEmpty { control.label += ": " + button.tip }
            icons.append(icon)
            controls.append(control)
            x += width
        }
        return (icons, controls)
    }

    /// A message's age in a line of buttons at `top`, its words' `start` or `end` there: drawn with the pointer only.
    func sentTime(_ at: Double, start: CGFloat = 0, end: CGFloat? = nil, top: CGFloat, context: BlockLayoutContext)
        -> (glyphs: [PlacedGlyph], width: CGFloat, changesAt: Double, tip: PlacedTip) {
        let minute = (context.now / 60_000).rounded(.down) * 60_000
        let words = Self.messageAge(at: at, now: minute), width = Self.lineWidth(words, timeFont)
        var builder = DisplayBuilder()
        builder.append(words, font: timeFont, color: MacColor.muted.index)
        let laid = TextLayoutEngine.layout(builder, fonts: context.fonts, left: end.map { $0 - width } ?? start, top: top + 2, width: 100_000,
                                           lineHeight: .page(24), wrap: false)
        let glyphs = laid.glyphs.map { glyph in
            var glyph = glyph
            glyph.revealsOnHover = true
            return glyph
        }
        let place = CGRect(x: end.map { $0 - width } ?? start, y: top + 2, width: width, height: 24)
        return (glyphs, width, Self.nextMessageAge(at: at, now: minute), PlacedTip(rect: place, words: Self.exactTime(at), isAbove: true))
    }

    /// When a message was sent, as a browser writes it (relativeTime.ts `exactTime`): "Oct 20, 2026, 10:16 PM". The system parts the day
    /// from the time by a word where a browser has a comma.
    static func exactTime(_ at: Double, locale: Locale = .current) -> String {
        let format = DateFormatter()
        format.locale = locale
        format.setLocalizedDateFormatFromTemplate("MMMdyyyyjmm")
        format.dateFormat = format.dateFormat.replacingOccurrences(of: "(y+) '[^']+' ([hHjkK])", with: "$1, $2", options: .regularExpression)
        return format.string(from: Date(timeIntervalSince1970: at / 1000)).replacingOccurrences(of: "\u{202F}", with: " ")
    }

    /// A turn's footer as the page has it. `middle`: its buttons' in the block. One in the gap (``RowOffer/Place/under(_:)``) is not
    /// there at rest, and has no height.
    func footer(_ offer: RowOffer, middle: CGFloat, height: CGFloat, rests: Bool, words: String?, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var top = middle - Self.offerLine / 2, gap: CGFloat = 6, height = height, reach: [CGRect] = []
        if case .under(let drop) = offer.place {
            (top, gap, height) = (CGFloat(drop), 8, 0)
            reach = [CGRect(x: col.left - 4, y: top, width: col.right - col.left + 8, height: Self.offerLine)]
        }
        let buttons = Self.buttons(offer.buttons, left: col.left - 4, top: top, rests: rests)
        var glyphs: [PlacedGlyph] = [], end = buttons.controls.last?.rect.maxX ?? col.left - 2
        if let words {
            var builder = DisplayBuilder()
            builder.append(words, font: body, color: MacColor.muted.index)
            let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: end + 6, top: top + 4, width: 400, lineHeight: .page(20), wrap: false)
            glyphs = text.glyphs
            end += 6 + text.maxLineWidth
        }
        let time = offer.at.map { sentTime($0, start: end + gap, top: top, context: context) }
        return LaidBlock(height: height, glyphs: glyphs + (time?.glyphs ?? []), rects: [], icons: buttons.icons, lines: [], text: "", links: [],
                         linkRanges: [], imageFrame: nil, controls: buttons.controls, changesAt: time?.changesAt, reach: reach,
                         tips: time.map { [$0.tip] } ?? [])
    }
}
