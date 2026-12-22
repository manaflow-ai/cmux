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
        let laid = block.kind == .codeLine ? codeLine(block, item: item, top: top, col: inner, context: context)
            : markdown(block, item: item, top: top, col: inner, context: context)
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
            icons.append(PlacedIcon(rect: copy, name: MacAgentPaneMarks.icon("action.copy"), color: MacColor.messageCopy.index))
            controls.append(PlacedControl(rect: copy.insetBy(dx: -4, dy: -4), action: "copy-message", label: "Copy", radius: 6,
                                          hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index))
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
                                           width: col.proseWidth - 24, lineHeight: .fixed(20), wrap: false)
        let mid = top + 16
        let glyph: CGFloat = 14 * 24 / 19
        let mark = tone < 0
            ? PlacedIcon(rect: CGRect(x: col.left, y: top + 8, width: 16, height: 16), name: MacAgentPaneMarks.icon("tool.group"),
                         color: open ? MacColor.text.index : MacColor.activity.index)
            : PlacedIcon(rect: CGRect(x: col.left + 8 - glyph / 2, y: mid - glyph / 2, width: glyph, height: glyph),
                         name: MacAgentPaneMarks.icon("task.ai"), color: MacColor.tone0.index + UInt8(min(4, tone)))
        let chevron = PlacedIcon(rect: CGRect(x: col.left + 24 + text.maxLineWidth + 6, y: top + 11, width: 10, height: 10),
                                 name: MacAgentPaneMarks.icon(open ? "disclosure.expanded" : "disclosure.collapsed"),
                                 color: open ? MacColor.text.index : MacColor.muted.index)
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

    /// Fields: `received-details`. "Details" and its chevron on the card's left edge; opened, the message as the agent
    /// got it (cmux's envelope) follows as the item's output lines.
    func receivedDetails(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let left = col.left + 16, rowTop = top + 10
        var builder = DisplayBuilder()
        builder.append("Details", font: caption, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: rowTop + 7, width: 200,
                                           lineHeight: .fixed(18), wrap: false)
        let open = MacAgentPaneMarks.isOpen(item)
        let chevron = PlacedIcon(rect: CGRect(x: left + text.maxLineWidth + 3, y: rowTop + 11, width: 10, height: 10),
                                 name: MacAgentPaneMarks.icon(open ? "disclosure.expanded" : "disclosure.collapsed"),
                                 color: MacColor.muted.index)
        // Pointed at, the word and its chevron take the text's ink (`.cv-received__more:hover`; verify 558bb23 7c).
        let control = PlacedControl(rect: CGRect(x: left - 2, y: rowTop + 6, width: text.maxLineWidth + 18, height: 20),
                                    action: "toggle", label: "Details", radius: 4, hoverInk: MacColor.text.index)
        // Open, the prompt's card starts 12 under the line's middle (its 20 px row, then 2: `.cv-received__details`).
        return LaidBlock(height: rowTop + (open ? 28 : 32), glyphs: text.glyphs, rects: [], icons: [chevron], lines: [],
                         text: "", links: [], linkRanges: [], imageFrame: nil, controls: [control])
    }

    /// One line of an opened message's Details: the prompt as the agent got it, in its own output card (`.cv-tool-output`:
    /// 12/18 Menlo muted, padded 8 and 12, the card's ring and radius) under the Details line, the card's edge. React
    /// stops the card at 240 and scrolls it; this draws every line. Under the card the error card keeps React's 26.
    func detailsLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        // The item's first block is the Details line (its header): the card starts at the prompt's first line (the
        // scanner marks it; a layout snapshot rebases every line's `start` to 0).
        let first = block.kind == .toolLine && block.flags.contains(.firstInGroup), last = block.flags.contains(.lastInItem)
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
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left + 12, top: first ? 8 : 0,
                                           width: col.right - left - 24, lineHeight: .fixed(18), wrap: true)
        let bottom = (text.bottom + (last ? 8 : 0)).rounded(.up)
        var slice = card(CGRect(x: left, y: 0, width: col.right - left, height: bottom), top: first, bottom: last)
        // `.cv-tool-output`'s ring is the card line (the ink at 10% over the card), as a Shell card's: 61 on dark.
        slice[0].color = MacColor.shellLine.index
        return finish(text, height: bottom + (last ? 7 : 0), rects: slice)
    }
}
