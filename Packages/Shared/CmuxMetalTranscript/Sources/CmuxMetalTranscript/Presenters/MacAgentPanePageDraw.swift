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
        case .note where page.trailing: trailingRow(page, top: top, col: col, context: context)
        case .live, .note: wordsRow(item, page, top: top, col: col, context: context)
        case .date: dateRow(page.label, top: top, col: col, context: context)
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
                                           width: col.proseWidth - (page.toggles ? 15 : 0), lineHeight: .fixed(20), wrap: page.kind == .note)
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        if page.toggles {
            icons.append(PlacedIcon(rect: CGRect(x: col.proseLeft + text.maxLineWidth + 5, y: top + 11, width: 10, height: 10),
                                    name: MacAgentPaneMarks.icon(open ? "disclosure.expanded" : "disclosure.collapsed"),
                                    color: MacColor.muted.index))
            controls.append(PlacedControl(rect: CGRect(x: col.proseLeft - 4, y: top + 2, width: text.maxLineWidth + 23, height: 28),
                                          action: "toggle", label: words, radius: 6, hover: MacColor.controlHover.index,
                                          pressed: MacColor.controlPressed.index))
        }
        return finish(text, height: text.bottom + 6, icons: icons, controls: controls, changesAt: page.nextTick(after: context.now))
    }

    /// Words under a bubble (conversation.css `.cv-user__pending`, `.cv-user__send-now`): 12/16 muted, ending at the bubble's
    /// right edge; its press, when it has one, is the page's.
    private func trailingRow(_ page: MacAgentPanePageRow, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let small = Self.system(12, bold: false)
        let width = Self.lineWidth(page.label, small).rounded(.up), left = max(col.left, col.right - width - 4)
        var builder = DisplayBuilder()
        builder.append(page.label, font: small, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: col.right - left,
                                           lineHeight: .fixed(16), wrap: false)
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
                                           lineHeight: .fixed(20), wrap: false)
        return LaidBlock(height: text.bottom, glyphs: text.glyphs, rects: [], lines: [], text: "", links: [], linkRanges: [], imageFrame: nil)
    }

    /// A footer with a word of its own beside its buttons ("Stopped", its field `say:<word>`), at the buttons' end.
    func footerWords(_ laid: LaidBlock, _ item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        guard let words = MacAgentPaneMarks.fields(item).last, words.hasPrefix("say:") else { return laid }
        let last = laid.controls.last?.rect ?? CGRect(x: col.left - 2, y: laid.height - 26, width: 0, height: 20)
        var builder = DisplayBuilder()
        builder.append(String(words.dropFirst(4)), font: body, color: MacColor.muted.index)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: last.maxX + 6, top: last.minY, width: 400,
                                           lineHeight: .fixed(20), wrap: false)
        return LaidBlock(height: laid.height, glyphs: laid.glyphs + text.glyphs, rects: laid.rects, icons: laid.icons, lines: [],
                         text: "", links: [], linkRanges: [], imageFrame: nil, controls: laid.controls)
    }

    /// One line of an opened thought (ThoughtRow.tsx): the row's 13/20 muted prose in the label's column, no card.
    func thoughtLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let last = block.flags.contains(.lastInItem)
        var builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            let style = MarkdownTextStyle(body: row, bold: Self.system(13, bold: true), italic: row, boldItalic: row, code: code,
                                          text: MacColor.muted.index, secondary: MacColor.muted.index, link: MacColor.muted.index,
                                          codeText: MacColor.muted.index)
            InlineMarkdown.append(bytes, range, style: style, color: MacColor.muted.index, into: &builder)
        }
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.proseLeft + 24, top: 0,
                                           width: col.proseWidth - 24, lineHeight: .fixed(20))
        return finish(text, height: max(text.bottom, 10) + (last ? 8 : 0))
    }

    /// One file of an opened edit (EditDiff.tsx): its header and lines in a card of their own, 4 under its line, or one more
    /// file of the edited-files card over it (flag `c`), which stays open below while another follows (`j`).
    func fileCard(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let flags = Self.editFlags(item), joins = flags.contains("c")
        let cardTop = joins ? top : top + 4
        let file = editFileRow(item, top: cardTop, head: 0, col: col, context: context)
        let bare = !MacAgentPaneMarks.isOpen(item) || context.itemLength == 0
        let closes = bare && !flags.contains("j")
        let outer = CGRect(x: col.left, y: cardTop, width: col.right - col.left, height: file.height - cardTop)
        let inner = CGRect(x: outer.minX + 1, y: outer.minY + (joins ? 0 : 1), width: outer.width - 2,
                           height: outer.height - (joins ? 0 : 1) - (closes ? 1 : 0))
        let corners: UInt8 = (joins ? 0 : 3) | (closes ? 12 : 0)
        let card = [PlacedRect(rect: outer, color: MacColor.editCardRing.index, radius: corners == 0 ? 0 : 10, corners: corners),
                    PlacedRect(rect: inner, color: MacColor.editCard.index, radius: corners == 0 ? 0 : 9, corners: corners)]
        // Its header's rule over itself is the card's edge when nothing stands over it.
        return LaidBlock(height: file.height, glyphs: file.glyphs, rects: card + file.rects.dropFirst(joins ? 0 : 1),
                         icons: file.icons, lines: [], text: Self.editPath(item), links: [], linkRanges: [], imageFrame: nil,
                         controls: file.controls)
    }
}
