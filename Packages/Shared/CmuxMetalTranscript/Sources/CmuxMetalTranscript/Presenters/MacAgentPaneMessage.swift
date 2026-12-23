import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation

/// Another agent's message opened (IncomingMessageCard.tsx, AgentMessageRow.css `.cv-agentmsg__card`, CardCopy.css),
/// a delivered inbox notice's "Received N messages" row (LaneNoticeBatch.tsx, MessageGroupHead.tsx) and the opened
/// message's Details (`.cv-received__more`), as the Mac mapping sends them (``MacAgentPaneMarks``).
/// Measured off the React pane at 1x (verify ea00197c agentmsg-open): the card 12 under its line, 16 in from the row
/// (the icon column) to the row's end, radius 8, its ring the text at 12% over the card, the words 12 in on every side;
/// the corner Copy a 14 px glyph centred 17 in from the card's top and end, muted at 45% at rest; Details 12/18 muted,
/// on the card's left edge, its middle 26 under the card.
extension MacAgentPanePresenter {
    /// One block of an opened message's words (a `.text` item titled `message`): the reply's Markdown laid out in the
    /// card's padding, the card drawn as one slice per block so the message keeps a single card however it breaks.
    func messageBody(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let first = block.flags.contains(.firstInItem), last = block.flags.contains(.lastInItem)
        let left = col.left + 16, pad: CGFloat = 12
        let inner = Column(left: left + pad, right: col.right - pad)
        let cardTop: CGFloat = first ? 12 : 0
        let top = cardTop + (first ? pad : 0)
        let laid = reply(block, item: item, top: top, col: inner, context: context)
        // Whole pixels, so the card's slices meet on a pixel edge (no seam) and its ring lands crisp.
        let bottom = (laid.height + (last ? pad : 0)).rounded(.up)
        let corners: UInt8 = (first ? 3 : 0) | (last ? 12 : 0)
        let outer = CGRect(x: left, y: cardTop, width: col.right - left, height: bottom - cardTop)
        let inset = CGRect(x: outer.minX + 1, y: outer.minY + (first ? 1 : 0), width: outer.width - 2,
                           height: outer.height - (first ? 1 : 0) - (last ? 1 : 0))
        let slice = [PlacedRect(rect: outer, color: MacColor.messageRing.index, radius: corners == 0 ? 0 : 8, corners: corners),
                     PlacedRect(rect: inset, color: MacColor.card.index, radius: corners == 0 ? 0 : 7, corners: corners)]
        var icons = laid.icons, controls = laid.controls
        if first {
            // `.cv-card-copy`: floated into the card's corner; the button's 22 px box takes the hover.
            let copy = CGRect(x: col.right - 17 - 7, y: cardTop + 17 - 7, width: 14, height: 14)
            // It is faint until the pointer is on the card, and lit under it.
            var icon = PlacedIcon(rect: copy, name: MacAgentPaneMarks.icon("action.copy"), color: MacColor.muted.index, revealsOnHover: true)
            icon.rests = 0.45
            var button = iconButton(copy.insetBy(dx: -4, dy: -4), action: "copy-message", label: "Copy")
            button.doneInk = MacColor.text.index
            icons.append(icon)
            controls.append(button)
        }
        return LaidBlock(height: bottom, glyphs: laid.glyphs, rects: slice + laid.rects, icons: icons, lines: laid.lines,
                         text: laid.text, links: laid.links, linkRanges: laid.linkRanges, imageFrame: laid.imageFrame,
                         controls: controls, sideways: laid.sideways)
    }

    /// Fields: `received-group`, the count ("Received 2 messages"), the sender's tone (0 to 4; -1: several senders,
    /// the messages glyph). A tool row: the mark in the icon column, the count in the activity colour, a chevron.
    func receivedGroup(_ item: TranscriptItem, fields: [String], top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let count = fields.count > 1 ? fields[1] : ""
        let tone = fields.count > 2 ? Int(fields[2]) ?? 0 : 0
        // Open, its words, mark and chevron stay lit (MessageGroupHead.css `[aria-expanded="true"]`).
        let open = MacAgentPaneMarks.isOpen(item)
        var builder = DisplayBuilder()
        builder.append(count, font: row, color: open ? MacColor.text.index : MacColor.activity.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 24, top: top + 6,
                                           width: col.proseWidth - 24, lineHeight: .page(20), wrap: false)
        let mid = top + 16
        let glyph: CGFloat = 14
        let mark = tone < 0
            ? PlacedIcon(rect: CGRect(x: col.left, y: top + 8, width: 16, height: 16), name: MacAgentPaneMarks.icon("tool.group"),
                         color: open ? MacColor.text.index : MacColor.activity.index)
            : PlacedIcon(rect: CGRect(x: col.left + 8 - glyph / 2, y: mid - glyph / 2, width: glyph, height: glyph),
                         name: MacPackIcon("task.ai", row: true).atlasName, color: MacColor.tone0.index + UInt8(min(4, tone)))
        let chevron = Self.chevron(after: col.left + 24 + text.maxLineWidth, mid: mid, open: open, color: open ? MacColor.text.index : MacColor.muted.index)
        // A tool row's words light under the pointer, its chevron with them; never a plate behind the row, hovered,
        // pressed or after the click opened it (MessageGroupHead.css: "it lights its words, never a plate behind
        // them"; conversation.css: "a click or an opened row leaves no white behind"). The mark is a control of its own
        // (a press on it opens the row too; no label: VoiceOver has the row's one button), so the lift never reaches
        // its ink, as React's glyph never lights.
        let words = CGRect(x: col.left + 20, y: top + 2, width: text.maxLineWidth + 24, height: 28)
        let controls = [
            PlacedControl(rect: CGRect(x: col.left - 4, y: top + 2, width: words.minX - (col.left - 4), height: 28),
                          action: "toggle", label: "", radius: 6),
            PlacedControl(rect: words, action: "toggle", label: count, radius: 6, hoverInk: MacColor.text.index),
        ]
        return finish(text, height: top + 32, icons: [mark, chevron], controls: controls)
    }

    /// Fields: `received-details`, its word ("Details" without one; a sent message's is "Raw"). The word and its chevron on the
    /// card's left edge; opened, the message as the agent got it (cmux's envelope) follows as the item's output lines.
    func receivedDetails(_ item: TranscriptItem, fields: [String], top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let left = col.left + 16, rowTop = top + 10
        let word = fields.count > 1 && !fields[1].isEmpty ? fields[1] : "Details"
        var builder = DisplayBuilder()
        builder.append(word, font: caption, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: rowTop + 7, width: 200,
                                           lineHeight: .page(18), wrap: false)
        let open = MacAgentPaneMarks.isOpen(item)
        let chevron = Self.chevron(after: left + text.maxLineWidth, gap: 2, mid: rowTop + 16, open: open)
        // Pointed at, the word and its chevron take the text's ink (`.cv-received__more:hover`; verify 558bb23 7c).
        let control = PlacedControl(rect: CGRect(x: left - 2, y: rowTop + 6, width: text.maxLineWidth + 18, height: 20),
                                    action: "toggle", label: word, radius: 4, hoverInk: MacColor.text.index)
        // Open, the prompt's card starts 12 under the line's middle (its 20 px row, then 2: `.cv-received__details`).
        return LaidBlock(height: rowTop + (open ? 28 : 32), glyphs: text.glyphs, rects: [], icons: [chevron], lines: [],
                         text: "", links: [], linkRanges: [], imageFrame: nil, controls: [control])
    }

    /// One line of an opened message's Details: the prompt as the agent got it, in its own output card (`.cv-tool-output`:
    /// 12/18 Menlo muted, padded 8 and 12, the card's ring and radius) under the Details line, the card's edge. Past 240 it
    /// scrolls (``detailsBox(_:)``). Under the card the error card keeps React's 26.
    func detailsLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        // The item's first block is the Details line (its header): the card starts at the prompt's first line (the
        // scanner marks it; a layout snapshot rebases every line's `start` to 0).
        let first = block.kind == .toolLine && block.flags.contains(.firstInGroup), last = block.flags.contains(.lastInItem)
        let left = col.left + 16
        let text = detailsText(block, item: item, top: first ? 8 : 0, col: col, boxed: context.boxed, context: context)
        let bottom = (text.bottom + (last ? 8 : 0)).rounded(.up)
        let slice = card(CGRect(x: left, y: 0, width: col.right - left, height: bottom), top: first, bottom: last)
        return finish(text, height: bottom + (last ? Self.detailsFoot : 0), rects: slice)
    }

    /// Fields: `aside`, small words of their own under a message ("Replied"), and "1" when they say what failed
    /// (`.cv-message__note`, 12 on 16).
    func asideRow(_ fields: [String], top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var builder = DisplayBuilder()
        builder.append(fields.count > 1 ? fields[1] : "", font: caption, color: (fields.last == "1" ? MacColor.failure : .muted).index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left, top: top, width: col.right - col.left, lineHeight: .page(16), wrap: true)
        return finish(text, height: text.bottom)
    }

    /// What an opened Details keeps under its card, and how tall the card may be (`.cv-tool-output` `max-height`).
    private static let detailsFoot: CGFloat = 7, detailsMost: CGFloat = 240

    /// One line of it. A card that scrolls keeps 8 at its right for the scrollbar (scrollers.ts), as an output's does.
    private func detailsText(_ block: Block, item: TranscriptItem, top: CGFloat, col: Column, boxed: Bool, context: BlockLayoutContext) -> TextLayout {
        var builder = DisplayBuilder()
        if block.kind == .toolMore {
            builder.append("\(block.extra) more lines", font: code, color: MacColor.muted.index)
        } else {
            item.text.withUnsafeBufferPointer { bytes in
                let range = Int(block.start)..<min(Int(block.end), bytes.count)
                builder.append(bytes: bytes, range, font: code, color: MacColor.muted.index)
                if range.isEmpty { builder.append(" ", font: code, color: MacColor.muted.index) }
            }
        }
        let left = col.left + 16
        return TextLayoutEngine.layout(builder, fonts: context.fonts, left: left + 12, top: top,
                                       width: col.right - left - 24 - (boxed ? 8 : 0), lineHeight: .page(18), wrap: true)
    }

    /// Whether the card is taller than it may be, laid out as wide as it is without a scrollbar.
    func detailsOverflow(_ item: TranscriptItem, lines: Int, context: BlockLayoutContext) -> Bool {
        let most = Self.detailsMost - 16 + 0.5
        // Thirteen lines are, and more than any twelve hold.
        if CGFloat(lines) * 18 > most || item.text.count > 9_000 { return true }
        let col = column(item, context)
        var height: CGFloat = 0, from = 0
        for line in item.text.split(separator: 10, omittingEmptySubsequences: false) {
            let block = Block(item: 0, kind: .toolLine, flags: [], start: Int32(from), end: Int32(from + line.count))
            height += detailsText(block, item: item, top: 0, col: col, boxed: false, context: context).bottom
            if height > most { return true }
            from += line.count + 1
        }
        return false
    }

    /// Its paddings go by with its words, which the card's edges cut.
    func detailsBox(_ col: Column) -> ScrollBoxRule {
        var rule = ScrollBoxRule(height: Double(Self.detailsMost) - 8)
        (rule.left, rule.right) = (Double(col.left) + 16, Double(col.right))
        (rule.head, rule.over, rule.foot) = (8, 8, Double(Self.detailsFoot))
        rule.card = .init(left: rule.left, right: rule.right, radius: 12, ring: MacColor.cardRing.index)
        rule.bar = ScrollBoxRule.Bar(width: 4, right: 2, ends: 2, least: 4, timing: .page, color: MacColor.outputThumb.index)
        rule.bar?.over = 8
        return rule
    }
}
