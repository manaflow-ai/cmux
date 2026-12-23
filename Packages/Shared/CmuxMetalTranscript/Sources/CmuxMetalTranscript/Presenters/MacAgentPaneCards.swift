import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// The pane's cards the Mac mapping sends as marked items (``MacAgentPaneMarks``): a failed turn's error card
/// (TurnRows.tsx `TurnFailure`, conversation.css `.cv-turn-error--card`) and a turn's footer row (`TurnFooter`,
/// `.cv-message-footer-row`). Every button is a ``PlacedControl`` whose action the host runs as the pane does.
/// Geometry measured off the React pane (verify ff8019c6, 1x): the card 19 under its fold, 12 in, a 16 px mark, the
/// sentence on an 18 px line, the actions 8 under it (28 tall, 8 apart, 12 px text padded 4/8), Details 8 under them.
extension MacAgentPanePresenter {
    /// A turn's footer (Copy, Fork, Read aloud, More) is the pane's buttons, not the conversation: React's copy
    /// never takes it, and VoiceOver reads its buttons, not a row (the verifier on cfda91f: a copy across two
    /// replies fell back to page copy and dropped their links, and the row's label read out its control ids).
    /// A row hidden in a closed fold draws nothing, so it is never read or copied either (the verifier's empty
    /// "Agent: Tool call, , completed." item was one of these zero-height stubs).
    public func isChrome(_ item: TranscriptItem) -> Bool {
        if MacAgentPaneMarks.isHidden(item) { return true }
        guard item.kind == .tool, MacAgentPaneMarks.plainTitle(item.title).hasPrefix(MacAgentPaneMarks.card) else { return false }
        let kind = MacAgentPaneMarks.fields(item).first ?? ""
        return kind.hasPrefix("footer") || kind == "end"
    }

    /// A turn's buttons show while the pointer is on any of its rows, its prompt's apart, which has its own (list/useTurnPointer.ts).
    /// Another agent's message shows its age too, and what stands under a prompt is the prompt's.
    public func revealed(by item: Int, in items: [TranscriptItem]) -> [Int] {
        if MacAgentPanePageRow(items[item])?.trailing == true, let prompt = items[..<item].lastIndex(where: { $0.role == .user }) { return [prompt] }
        var shown = Self.isCard(items[item], "received") ? [item] : []
        for index in items[item...].indices {
            if items[index].role == .user { return index == item ? [item] : shown }
            if Self.isCard(items[index], "footer") { return shown + [index] }
        }
        return shown
    }

    /// A prompt's buttons are there at once (conversation.css `.cv-user__actions`).
    public func fades(_ item: TranscriptItem) -> Bool { item.role != .user }

    public func reach(width: CGFloat) -> ClosedRange<CGFloat> { column(width).left ... max(column(width).left, column(width).right) }

    private static func isCard(_ item: TranscriptItem, _ kind: String) -> Bool {
        item.kind == .tool && MacAgentPaneMarks.isCard(item) && MacAgentPaneMarks.fields(item).first?.hasPrefix(kind) == true
    }

    /// What VoiceOver says before an item's text, from the drawn titles, never the mapping's marks or card fields: a
    /// fold row says only its line ("Worked for 0s", once), the error card its sentence, a row its label.
    public func accessibilityKind(_ item: TranscriptItem) -> String? {
        if item.role == .user, let sender = item.leaves?.lazy.compactMap(\.sender).first { return sender.label + ". " }
        // An argument's own words are its name and value; the card's heading stands over the first.
        if let page = MacAgentPanePageRow(item), page.kind != .line {
            // Drawn beside its text, or in place of any.
            if let news = page.news { return page.kind == .head ? news.label + ". " : news.label }
            if page.kind == .date { return page.label }
            return page.kind == .field && !page.head.isEmpty ? page.head + ", " : ""
        }
        if MacAgentPaneMarks.isFold(item) { return "" }
        if MacAgentPaneMarks.isCard(item) {
            let fields = MacAgentPaneMarks.fields(item)
            return fields.first == "error" && fields.count > 1 ? fields[1] + " " : ""
        }
        switch item.kind {
        // The row's own text already says its title; the kind names only what the words do not.
        case .tool:
            return item.status == .failed ? "Tool call, failed. " : "Tool call. "
        case .diff:
            // Its counts, or the lines a read has, are no text of the card's.
            let counts = MacAgentPaneMarks.title(item).split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false).dropFirst().prefix(2)
            var kind = Self.editFlags(item).contains("r") ? "Read" : "Edit"
            if item.status == .failed { kind += ", failed" }
            for count in counts where !count.isEmpty { kind += ", " + count }
            return kind + ". "
        default: return nil
        }
    }

    /// A selection running into a code card from above copies its header line too ("TypeScript", as React's page
    /// copy does); a fence with no tag draws no header, and a card of the page's has the page's words in its own.
    public func pageCopyPrefix(_ block: Block, item: TranscriptItem) -> String? {
        guard block.kind == .codeLine, block.flags.contains(.firstInGroup) else { return nil }
        if case .code(let card)? = item.leaf(of: block)?.kind { return card.label }
        guard CodeLanguage(rawValue: block.meta) != .plain else { return nil }
        return Self.languageLabel(item.fenceTag(at: Int(block.extra)))
    }

    func cardBlock(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let fields = MacAgentPaneMarks.fields(item)
        switch fields.first {
        case "error": return errorCard(item, fields: fields, top: top, col: col, context: context)
        case "received": return receivedLine(item, fields: fields, top: top, col: col, context: context)
        case "received-group": return receivedGroup(item, fields: fields, top: top, col: col, context: context)
        case "received-details": return receivedDetails(item, fields: fields, top: top, col: col, context: context)
        case "context": return contextLine(item, fields: fields, top: top, col: col, context: context)
        case "aside": return asideRow(fields, top: top, col: col, context: context)
        // The page's own rows bring their buttons beside the title.
        case "footer" where item.offer != nil, "footer-rest" where item.offer != nil:
            guard let offer = item.offer else { return Self.empty }
            let words = fields.last.flatMap { $0.hasPrefix("say:") ? String($0.dropFirst(4)) : nil }
            let foot = top + Self.footerRoom(fields.dropFirst().first, bare: offer.buttons.isEmpty)
            return footer(offer, middle: foot + 5, height: foot + 21, rests: fields.first == "footer", words: words, col: col, context: context)
        case "footer": return footer(fields.dropFirst(), top: top, col: col, visible: true, bottom: 0)
        case "footer-rest": return footer(fields.dropFirst(), top: top, col: col, visible: false, bottom: 0)
        // The chat's last: the room the pane keeps under its last turn (``footRoom``; the Metal side has no composer of
        // its own, so this stands for the page's bottom inset).
        case "footer-end": return footer(fields.dropFirst(), top: top, col: col, visible: true, bottom: footRoom)
        // The same room under a last turn that has no footer (it ended on its fold or a row).
        case "end": return LaidBlock(height: top + footRoom, glyphs: [], rects: [], lines: [], text: "", links: [], linkRanges: [],
                                     imageFrame: nil)
        default: return Self.empty
        }
    }

    /// Fields: `error`, the sentence, the actions (`id=label=primary`, tab-separated), the raw error (Details), `row`, `plain`,
    /// and what became of a retry.
    private func errorCard(_ item: TranscriptItem, fields: [String], top: CGFloat, col: Column,
                           context: BlockLayoutContext) -> LaidBlock {
        // 5 more under a row of its turn's work than under its fold (`row`: React 41 under a message line's middle, 26
        // under a message card; verify ea00197c agentmsg-open).
        let cardTop = top + 19 + (fields.count > 4 && fields[4] == "row" ? 5 : 0), lead = col.left + 12, textLeft = col.left + 36
        var glyphs: [PlacedGlyph] = [], rects: [PlacedRect] = [], icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        func line(_ string: String, font: CTFont, color: MacColor, left: CGFloat, top: CGFloat, width: CGFloat,
                  height: CGFloat, wrap: Bool = false) -> TextLayout {
            var builder = DisplayBuilder()
            builder.append(string, font: font, color: color.index)
            return TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: width,
                                           lineHeight: .page(height), wrap: wrap)
        }
        // The cause: the mark on the lead, the sentence clear of the × (the card's 12 padding, then the cause's
        // padding-inline-end 24 + 8; verify 627660d r-narrow-failcard: Metal left only 28 and wrapped a line short).
        icons.append(PlacedIcon(rect: CGRect(x: lead, y: cardTop + 12, width: 16, height: 16),
                                name: MacAgentPaneMarks.icon("status.failure"), color: MacColor.failure.index))
        let cause = line(fields.count > 1 ? fields[1] : "", font: body, color: .text, left: textLeft, top: cardTop + 11,
                         width: col.right - 12 - 32 - textLeft, height: 18, wrap: true)
        glyphs += cause.glyphs
        // The way out: one wrapping row of buttons (flex-wrap, gap 8), each as wide as its words plus 8 + 8 padding and
        // its 1 px border, unrounded: a row wraps only when the exact widths overflow the card's padding box (Metal's
        // rounded-up widths put Use an API key on its own row where React kept it beside Sign in again).
        var x = textLeft, y = cause.bottom + 8
        let specs = (fields.count > 2 ? fields[2] : "").split(separator: "\t").map { $0.split(separator: "=").map(String.init) }
        for spec in specs where spec.count == 3 {
            let primary = spec[2] == "1"
            let label = line(spec[1], font: caption, color: primary ? .actionInk : .text, left: 0, top: 0, width: 400, height: 18)
            let width = label.maxLineWidth + 18
            if x + width > col.right - 12 + 0.001, x > textLeft { x = textLeft; y += 36 }
            // Drawn on whole points, as a browser snaps a box's edges to pixels.
            let frame = CGRect(x: x.rounded(), y: y, width: (x + width).rounded() - x.rounded(), height: 28)
            let radius = corner(on: 28)
            rects.append(primary ? PlacedRect(rect: frame, color: MacColor.actionFill.index, radius: radius)
                                 : PlacedRect(rect: frame, color: TranscriptPalette.clear, radius: radius, strokeWidth: 1,
                                              strokeColor: MacColor.controlLine.index))
            glyphs += line(spec[1], font: caption, color: primary ? .actionInk : .text, left: x + 9, top: y + 5,
                           width: width, height: 18).glyphs
            controls.append(PlacedControl(rect: frame, action: spec[0], label: spec[1], radius: radius,
                                          hover: (primary ? MacColor.actionFillHover : .actionHover).index,
                                          pressed: (primary ? MacColor.actionFillHover : .actionHover).index))
            x += width + 8
        }
        // What became of a retry, after the buttons (`.cv-turn-error__note`), on a line of its own when they leave it no room.
        if fields.count > 6, !fields[6].isEmpty {
            let width = Self.lineWidth(fields[6], caption)
            if x + width > col.right - 12 + 0.001, x > textLeft { x = textLeft; y += 36 }
            glyphs += line(fields[6], font: caption, color: .muted, left: x, top: y + 5, width: col.right - 12 - x, height: 18).glyphs
        }
        // Details: a disclosure; open, the raw error under it.
        let open = MacAgentPaneMarks.isOpen(item)
        let detailsTop = y + 36
        let details = line("Details", font: caption, color: .muted, left: textLeft, top: detailsTop, width: 200, height: 18)
        glyphs += details.glyphs
        icons.append(Self.chevron(after: textLeft + details.maxLineWidth, gap: 2, mid: detailsTop + 9, open: open))
        controls.append(PlacedControl(rect: CGRect(x: textLeft - 2, y: detailsTop, width: details.maxLineWidth + 18, height: 18),
                                      action: "toggle", label: "Details", radius: 4, hoverInk: MacColor.text.index))
        var bottom = detailsTop + 18
        if open, fields.count > 3, !fields[3].isEmpty {
            let raw = line(fields[3], font: code, color: .muted, left: textLeft, top: bottom + 6,
                           width: col.right - 12 - textLeft, height: 18, wrap: true)
            glyphs += raw.glyphs
            bottom = raw.bottom
        }
        let cardBottom = bottom + 12
        let outer = CGRect(x: col.left, y: cardTop, width: col.right - col.left, height: cardBottom - cardTop)
        rects.insert(contentsOf: [PlacedRect(rect: outer, color: MacColor.cardRing.index, radius: 10),
                                  PlacedRect(rect: outer.insetBy(dx: 1, dy: 1), color: MacColor.card.index, radius: 9)], at: 0)
        // × (`cv-iconbtn--compact`, 20 px) at the card's top trailing corner, 4 in.
        let close = CGRect(x: col.right - 24, y: cardTop + 4, width: 20, height: 20)
        icons.append(PlacedIcon(rect: close.insetBy(dx: 3, dy: 3), name: MacAgentPaneMarks.icon("action.close"),
                                color: MacColor.muted.index))
        controls.append(iconButton(close, action: "dismiss", label: "Close"))
        return LaidBlock(height: cardBottom + 11, glyphs: glyphs, rects: rects, icons: icons, lines: [], text: "",
                         links: [], linkRanges: [], imageFrame: nil, controls: controls)
    }

    /// Fields: `action=icon` per button. 24 px squares side by side around 16 px glyphs, the first glyph on the column's edge
    /// (conversation.css `--cv-footer-button`, `--cv-footer-glyph`, `--cv-footer-overhang`), their middle 5 under the block's top;
    /// a retry's model menu is a 12 px chevron right after its square. At rest only the chat's last turn shows its row, and a turn
    /// that failed; an older one's shows while the pointer is on its turn (`footer-rest`, ``revealed(by:in:)``).
    /// A `pad` field: the row follows a reply's last paragraph, which keeps no room of its own below (a code card keeps
    /// 19); React's row sits 24 under either (measured at 2x), and an older turn's next prompt 74 under it. Under a
    /// turn that ended in its work (measured at 1x): `pad` too under its opened rows (the icons 40 under a tool row's
    /// line, 32 under a Shell card), `fold` under its closed fold (40 under the fold's line), `card` under an `Edited`
    /// card (the icons' middle 30 under the card's bottom, verify 9fd0e4ac inj-diff-dark).
    /// A row with no buttons (a turn that only took another agent's message, which React gives no footer) keeps only
    /// the room to the next turn's fold: 48 from its line's middle to the fold's, open or closed (measured at 1x). A
    /// failed turn that said nothing keeps 16 under its "Failed after" row (`quiet`, verify on ea00197 fail-older-gap).
    private func footer(_ buttons: ArraySlice<String>, top: CGFloat, col: Column, visible: Bool, bottom: CGFloat) -> LaidBlock {
        let named = buttons.first.map { ["pad", "fold", "card", "quiet"].contains($0) } ?? false
        let top = top + Self.footerRoom(buttons.first, bare: buttons.dropFirst().allSatisfy(\.isEmpty))
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        var x = col.left - 4
        for button in named ? buttons.dropFirst() : buttons {
            let parts = button.split(separator: "=").map(String.init)
            guard parts.count >= 2 else { continue }
            let narrow = parts[0] == "retry-model" || parts[1].hasPrefix("disclosure.")
            let frame = CGRect(x: x, y: top - 7, width: narrow ? 16 : 24, height: 24), glyph: CGFloat = narrow ? 12 : 16
            icons.append(PlacedIcon(rect: CGRect(x: frame.minX + (narrow ? 0 : 4), y: frame.midY - glyph / 2, width: glyph, height: glyph),
                                    name: MacAgentPaneMarks.icon(parts[1]), color: MacColor.muted.index))
            icons[icons.count - 1].isOffered = !visible
            controls.append(iconButton(frame, action: parts[0], label: parts.count > 2 ? parts[2] : Self.footerLabel(parts[0])))
            x = frame.maxX
        }
        return LaidBlock(height: top + 21 + bottom, glyphs: [], rects: [], icons: icons, lines: [], text: "", links: [],
                         linkRanges: [], imageFrame: nil, controls: controls)
    }

    private static func footerRoom(_ name: String?, bare: Bool) -> CGFloat {
        let rooms: [String: CGFloat] = bare ? ["pad": -0.5, "fold": 8, "quiet": -5] : ["pad": 19, "fold": 27, "card": 25]
        return name.flatMap { rooms[$0] } ?? 0
    }

    private static func footerLabel(_ action: String) -> String {
        switch action.split(separator: ":").first.map(String.init) ?? action {
        case "retry": "Retry"
        case "retry-model": "Retry with another model"
        case "fork": "Fork"
        case "copy": "Copy"
        case "speak": "Read aloud"
        case "more": "More"
        case "copy-turn": "Copy"
        case "timeline": "Show timeline"
        default: action
        }
    }
}
