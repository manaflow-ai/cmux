import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// The rows the page drew that have no drawing of their own among the cards and tool rows (``MacAgentPanePageRow``): the
/// running turn's status line, any other row's words, a timestamp line, an opened thought, and one file of an opened edit.
extension MacAgentPanePresenter {
    func pageRow(_ item: TranscriptItem, _ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        switch page.kind {
        case .line: toolRow(item, page: page, top: top, col: col, context: context)
        case .head: foldRow(item, page: page, top: top, col: col, context: context)
        case .note where page.news != nil: newsRow(page, top: top, col: col, context: context)
        case .note where page.trailing: trailingRow(page, top: top, col: col, context: context)
        case .note where page.names: callName(page, top: top, col: col, context: context)
        case .note where page.raw: rawRow(item, page, top: top, col: col, context: context)
        case .live, .note: wordsRow(item, page, top: top, col: col, context: context)
        case .date: dateRow(page.label, top: top, col: col, context: context)
        case .field: fieldTop(item, page, top: top, col: col, context: context)
        case .result: resultTop(item, page, top: top, col: col, context: context)
        case .found: foundTop(page, top: top, col: col, context: context)
        }
    }

    /// The live line (conversation.css `.cv-worked.is-below`) and a row of words: 14/20 muted at the prose edge, in a
    /// 32 px row while it is one line; words that open something have a chevron and are its button.
    private func wordsRow(_ item: TranscriptItem, _ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let words = page.words(at: context.now), open = MacAgentPaneMarks.isOpen(item)
        var builder = DisplayBuilder()
        builder.append(words, font: body, color: MacColor.muted.index)
        if let time = page.time(at: context.now) { builder.append("  " + time, font: body, color: MacColor.muted.index) }
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.proseLeft, top: top + 6,
                                           width: col.proseWidth - (page.toggles ? Self.chevronRoom : 0), lineHeight: .page(20), wrap: page.kind == .note)
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        if page.toggles {
            icons.append(Self.chevron(after: col.proseLeft + text.maxLineWidth, mid: top + 16, open: open))
            controls.append(PlacedControl(rect: CGRect(x: col.proseLeft - 4, y: top + 2, width: text.maxLineWidth + 23, height: 28),
                                          action: "toggle", label: words, radius: 6, hover: MacColor.controlHover.index,
                                          pressed: MacColor.controlPressed.index))
        }
        return finish(text, height: text.bottom + 6, icons: icons, controls: controls, changesAt: page.nextTick(after: context.now))
    }

    /// The line over what came since the reader looked (SinceDivider.tsx, unread.css): a rule in the accent across the column, its
    /// words at the rule's end, both on the middle of its 16. Glyphs only, as a date.
    private func newsRow(_ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        guard let news = page.news else { return Self.empty }
        // It stops short of the long words even where the short ones stand in their place: the two share a cell.
        let end = col.right - Self.lineWidth(news.label, sinceFont) - 8
        let rule = PlacedRect(rect: CGRect(x: col.proseLeft, y: top + 7.5, width: max(0, end - col.proseLeft), height: 1), color: MacColor.unread.index)
        return LaidBlock(height: top + 16, glyphs: newsWords(news, middle: top + 8, col: col, context: context), rects: [rule], lines: [], text: "",
                         links: [], linkRanges: [], imageFrame: nil)
    }

    /// Its words at the column's end, in a turn's line's type and ink: the short ones in a column of 360 or less, none at 150.
    func newsWords(_ news: MacAgentPanePageRow.News, middle: CGFloat, col: Column, context: BlockLayoutContext) -> [PlacedGlyph] {
        let room = col.right - col.proseLeft, words = room > 360 ? news.label : room > 150 ? news.word : ""
        guard !words.isEmpty else { return [] }
        var builder = DisplayBuilder()
        builder.append(words, font: sinceFont, color: MacColor.muted.index)
        return TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.right - Self.lineWidth(words, sinceFont), top: middle - 10, width: 100_000,
                                       lineHeight: .page(20), wrap: false).glyphs
    }

    /// Words in the line of a waiting prompt's buttons, over the middle of the gap: after a clock where the prompt's time is once
    /// it got there (PromptDelivery.tsx), or Send now, whose words end on the bubble's edge (PendingSteer.tsx).
    private func waitingRow(_ page: MacAgentPanePageRow, past: Double, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let sends = past == 0, font = sends ? ageFont : timeFont, width = Self.lineWidth(page.label, font), left = max(col.left, col.right - CGFloat(past) - width)
        var builder = DisplayBuilder()
        builder.append(page.label, font: font, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: 100_000, lineHeight: .page(16), wrap: false)
        guard sends else {
            let clock = PlacedIcon(rect: CGRect(x: left - 20, y: top + 2, width: 12, height: 12), name: MacAgentPaneMarks.icon("time.waiting"), color: MacColor.muted.index)
            return finish(text, height: text.bottom, icons: [clock])
        }
        let press = PlacedControl(rect: CGRect(x: left - 4, y: top - 6, width: width + 8, height: Self.offerLine), action: "toggle", label: page.label,
                                  hoverInk: MacColor.text.index)
        return finish(text, height: text.bottom, controls: page.toggles ? [press] : []).with(height: text.bottom, reach: [press.rect])
    }

    /// Words under a bubble (conversation.css `.cv-user__status`): 12/16 muted, ending 4 before the bubble's right edge; its press,
    /// when it has one, is the page's.
    private func trailingRow(_ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        if let past = page.past { return waitingRow(page, past: past, top: top, col: col, context: context) }
        let small = Self.system(12, bold: false)
        let width = Self.lineWidth(page.label, small).rounded(.up), left = max(col.left, col.right - width - 4)
        var builder = DisplayBuilder()
        builder.append(page.label, font: small, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: col.right - left,
                                           lineHeight: .page(16), wrap: false)
        let press = PlacedControl(rect: CGRect(x: left - 4, y: top - 2, width: width + 8, height: 20), action: "toggle", label: page.label,
                                  radius: 4, hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index)
        return finish(text, height: text.bottom, controls: page.toggles ? [press] : [])
    }

    /// A timestamp line with no bubble under it (DateLine.tsx): 14/20 muted, centred. Glyphs only, as over a bubble.
    private func dateRow(_ words: String, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var builder = DisplayBuilder()
        builder.append(words, font: body, color: MacColor.muted.index)
        let left = ((col.left + col.right - Self.lineWidth(words, body)) / 2).rounded()
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: col.right - left,
                                           lineHeight: .page(20), wrap: false)
        return LaidBlock(height: text.bottom, glyphs: text.glyphs, rects: [], lines: [], text: "", links: [], linkRanges: [], imageFrame: nil)
    }

    /// A footer with a word of its own beside its buttons ("Stopped", its field `say:<word>`), at the buttons' end.
    func footerWords(_ laid: LaidBlock, _ item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        guard item.offer == nil, let words = MacAgentPaneMarks.fields(item).last, words.hasPrefix("say:") else { return laid }
        let last = laid.controls.last?.rect ?? CGRect(x: col.left - 2, y: laid.height - 26, width: 0, height: 20)
        var builder = DisplayBuilder()
        builder.append(String(words.dropFirst(4)), font: body, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: last.maxX + 6, top: last.minY, width: 400,
                                           lineHeight: .page(20), wrap: false)
        return LaidBlock(height: laid.height, glyphs: laid.glyphs + text.glyphs, rects: laid.rects, icons: laid.icons, lines: [],
                         text: "", links: [], linkRanges: [], imageFrame: nil, controls: laid.controls)
    }

    /// One line of an opened thought (ThoughtRow.tsx): the row's 13/20 prose in the label's column, no card; muted while it
    /// streams, then in the text's tone.
    func thoughtLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let last = block.flags.contains(.lastInItem), tone = (item.status == .running ? MacColor.muted : .text).index
        var builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            let style = MarkdownTextStyle(body: row, bold: Self.system(13, bold: true), italic: row, boldItalic: row, code: code,
                                          text: tone, secondary: tone, link: tone, codeText: tone)
            InlineMarkdown.append(bytes, range, style: style, color: tone, into: &builder)
        }
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.proseLeft + 24, top: 0,
                                           width: col.proseWidth - 24, lineHeight: .page(20))
        return finish(text, height: max(text.bottom, 10) + (last && item.status == .running ? 8 : 0))
    }

    /// One file of an opened edit (EditDiff.tsx): its header and lines in a card of their own, 4 under its line, or one more
    /// file of the edited-files card over it (flag `c`), which stays open below while another follows (`j`).
    func fileCard(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let flags = Self.editFlags(item), joins = flags.contains("c"), frame = Self.diffFrame(item, col: col)
        let cardTop = joins ? top : top + 4
        let file = editFileRow(item, top: cardTop, head: 0, col: col, context: context)
        let bare = !MacAgentPaneMarks.isOpen(item) || context.itemLength == 0
        let closes = bare && !flags.contains("j")
        let card = diffSlice(frame, top: cardTop, height: file.height - cardTop, opens: !joins, closes: closes)
        // Its header's rule over itself is the card's edge when nothing stands over it.
        return LaidBlock(height: file.height + (closes ? frame.below : 0), glyphs: file.glyphs, rects: card + file.rects.dropFirst(joins ? 0 : 1),
                         icons: file.icons, lines: [], text: Self.editPath(item), links: [], linkRanges: [], imageFrame: nil,
                         controls: file.controls, tips: file.tips)
    }
}
