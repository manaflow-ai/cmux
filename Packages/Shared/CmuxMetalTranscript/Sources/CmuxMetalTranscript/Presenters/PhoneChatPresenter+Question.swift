#if os(iOS)
import CmuxMetalTranscriptCore
import CoreText
import UIKit

/// A question waiting for its answer, as UIKit's `QuestionCard` draws its page: the item's header and "1 of N",
/// the prompt, one 48 pt row per option (chosen: the selected fill and a filled mark), Back, then Next or Answer,
/// and Decline under the card. The host keeps the card's state (`AgentQuestionCardState`) and sends it the taps.
///
/// The item (kind `tool`, style `question`): title `header\tcounter\tprompt\tmulti` (multi `1`: "Choose any"),
/// one text line per option `o\tindex\tchosen\tlabel\tdetail\tmulti`, then `f\tback\tnext\tnextEnabled\tanswer\tanswerEnabled\tdecline`
/// (each flag `1` or `0`). Controls: `q:row:N`, `q:back`, `q:next`, `q:submit`, `q:decline`.
extension PhoneChatPresenter {
    func question(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        let x = out.left, width = out.width
        switch block.kind {
        case .toolHeader:
            let parts = item.title.components(separatedBy: "\t")
            let top = row.gap
            var y = top + 16
            let header = parts.first ?? "", counter = parts.count > 1 ? parts[1] : ""
            if !header.isEmpty || !counter.isEmpty {
                let caption = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .semibold) as CTFont
                let h = TextLayoutEngine.layout(builder(header.uppercased(), caption, Color.secondary), fonts: out.context.fonts,
                                                left: x + 16, top: y, width: width - 120, lineHeight: .fixed(18), wrap: false)
                out.add(h, selectable: false)
                if !counter.isEmpty {
                    var c = TextLayoutEngine.layout(builder(counter, footnote, Color.secondary), fonts: out.context.fonts,
                                                    left: 0, top: y, width: 100, lineHeight: .fixed(18), wrap: false)
                    c.offset(dx: x + width - 16 - c.maxLineWidth, dy: 0)
                    out.add(c, selectable: false)
                }
                y += 18 + 12
            }
            let prompt = TextLayoutEngine.layout(builder(parts.count > 2 ? parts[2] : "", headlineSemibold, Color.label),
                                                 fonts: out.context.fonts, left: x + 16, top: y, width: width - 32,
                                                 lineHeight: .fixed(ceil(CTFontGetAscent(headlineSemibold) + CTFontGetDescent(headlineSemibold)
                                                                         + CTFontGetLeading(headlineSemibold))))
            out.add(prompt)
            y = prompt.bottom
            if parts.count > 3, parts[3] == "1" {
                let any = TextLayoutEngine.layout(builder("Choose any", footnote, Color.secondary), fonts: out.context.fonts,
                                                  left: x + 16, top: y + 4, width: width - 32, lineHeight: .fixed(footnoteLine), wrap: false)
                out.add(any, selectable: false)
                y = any.bottom
            }
            y += 12
            cardSlice(&out, x: x, y: top, width: width, height: y - top, first: true, last: false,
                      fill: Color.card, border: nil, radius: 20)
            out.height = y
        case .toolLine:
            // A line block is laid out from its own line alone: an option carries its index.
            let start = min(Int(block.start), item.text.count)
            let line = String(decoding: item.text[start..<min(Int(block.end), item.text.count)], as: UTF8.self)
            let parts = line.components(separatedBy: "\t")
            if parts.first == "o" {
                option(Array(parts.dropFirst(2)), index: parts.count > 1 ? parts[1] : "0", x: x, width: width, &out)
            } else {
                footer(parts, x: x, width: width, &out)
            }
        default:
            out.height = 0
        }
    }

    /// `parts`: chosen, label, detail, multi.
    private func option(_ parts: [String], index: String, x: CGFloat, width: CGFloat, _ out: inout Out) {
        let chosen = parts.first == "1"
        let label = parts.count > 1 ? parts[1] : ""
        let detail = parts.count > 2 ? parts[2] : ""
        let multi = parts.count > 3 && parts[3] == "1"
        let rowX = x + 16, rowWidth = width - 32, textWidth = rowWidth - 28 - 30
        let title = TextLayoutEngine.layout(builder(label, body, Color.label), fonts: out.context.fonts, left: rowX + 14, top: 10,
                                            width: textWidth, lineHeight: .fixed(bodyLine))
        var bottom = title.bottom
        var detailLayout: TextLayout?
        if !detail.isEmpty {
            let d = TextLayoutEngine.layout(builder(detail, footnote, Color.secondary), fonts: out.context.fonts, left: rowX + 14,
                                            top: bottom + 2, width: textWidth, lineHeight: .fixed(footnoteLine))
            bottom = d.bottom
            detailLayout = d
        }
        let height = max(48, bottom + 10)
        var placedTitle = title
        if detailLayout == nil { placedTitle.offset(dx: 0, dy: (height - 20 - bodyLine) / 2) }
        let rect = CGRect(x: rowX, y: 0, width: rowWidth, height: height)
        cardSlice(&out, x: x, y: 0, width: width, height: height + 6, first: false, last: false, fill: Color.card, border: nil, radius: 20)
        out.rects.append(PlacedRect(rect: rect, color: chosen ? Color.chosen : Color.fill, radius: 14))
        out.add(placedTitle)
        if let detailLayout { out.add(detailLayout) }
        let mark = multi ? (chosen ? "checkmark.square.fill" : "square") : (chosen ? "checkmark.circle.fill" : "circle")
        out.icons.append(PlacedIcon(rect: CGRect(x: rowX + rowWidth - 14 - 20, y: (height - 20) / 2, width: 20, height: 20), name: mark,
                                    color: chosen ? Color.label : Color.secondary))
        out.control(rect, "q:row:\(index)", chosen ? "\(label), selected" : label, radius: 14)
        out.height = height + 6
    }

    private func footer(_ parts: [String], x: CGFloat, width: CGFloat, _ out: inout Out) {
        func flag(_ i: Int) -> Bool { parts.count > i && parts[i] == "1" }
        let top: CGFloat = 6, row: CGFloat = 44
        if flag(1) {
            let back = TextLayoutEngine.layout(builder("Back", subheadlineSemibold, Color.secondary), fonts: out.context.fonts,
                                               left: x + 16, top: top, width: 100, lineHeight: .fixed(row), wrap: false)
            out.add(back, selectable: false)
            out.control(CGRect(x: x + 8, y: top, width: max(44, back.maxLineWidth + 16), height: row), "q:back", "Back")
        }
        // The trailing capsule: Answer (primary) on the last page or once every item is answered, else Next.
        let answer = flag(4), next = flag(2)
        if answer || next {
            let enabled = answer ? flag(5) : flag(3)
            let words = answer ? "Answer" : "Next"
            // Disabled (nothing chosen yet): quiet words on the plain fill, and no control.
            let primary = answer && enabled
            let color = primary ? Color.background : (enabled ? Color.label : Color.tertiary)
            let text = TextLayoutEngine.layout(builder(words, subheadlineSemibold, color),
                                               fonts: out.context.fonts, left: 0, top: top + 6, width: 200, lineHeight: .fixed(32), wrap: false)
            let capsule = CGRect(x: x + width - 16 - text.maxLineWidth - 32, y: top + 6, width: text.maxLineWidth + 32, height: 32)
            out.rects.append(PlacedRect(rect: capsule, color: primary ? Color.label : Color.fill, radius: 16))
            var placed = text
            placed.offset(dx: capsule.minX + 16, dy: 0)
            out.add(placed, selectable: false)
            if enabled { out.control(capsule.insetBy(dx: -6, dy: -6), answer ? "q:submit" : "q:next", words, radius: 22) }
        }
        // No Back, Next or Answer (a single choice on the first page): the card ends under its options.
        let cardBottom = flag(1) || flag(2) || flag(4) ? top + row + 10 : 10
        cardSlice(&out, x: x, y: 0, width: width, height: cardBottom, first: false, last: true, fill: Color.card, border: nil, radius: 20)
        out.height = cardBottom
        guard flag(6) else { return }
        // A phone's answer can be refused (only the Mac may answer); a decline always goes through.
        let decline = TextLayoutEngine.layout(builder("Decline", subheadline, Color.secondary), fonts: out.context.fonts,
                                              left: x, top: cardBottom + 4, width: 100, lineHeight: .fixed(44), wrap: false)
        out.add(decline, selectable: false)
        out.control(CGRect(x: x - 8, y: cardBottom + 4, width: decline.maxLineWidth + 16, height: 44), "q:decline", "Decline")
        out.height = cardBottom + 48
    }
}
#endif
