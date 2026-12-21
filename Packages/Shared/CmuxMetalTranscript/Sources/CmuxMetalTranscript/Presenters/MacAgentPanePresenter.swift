import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation
import os
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The Mac look: the React agent pane's transcript (webviews `acpmux/conversation/conversation.css`,
/// `transcriptGrid.ts`, `Markdown.tsx`, `ToolRow.tsx`, `EditDiff.tsx`) at its shipped defaults (Interface Size 1,
/// 14 px chat font, detail level Normal), drawn by the shared renderer. Metal on the Mac is a rendering swap only:
/// every value here is the pane's; MacAgentPanePalette has its colors.
///
/// `detail`: `.normal` is the pane's default (tool output and edit diffs closed behind their rows, thoughts not
/// drawn); `.verbose` is its Verbose level (every row open), which the bench uses so the huge fixtures draw their
/// lines. An opened panel draws all of its lines; the pane caps one at 144-160 px and scrolls it inside.
public final class MacAgentPanePresenter: TranscriptPresenter, Sendable {
    public enum Detail: Sendable { case normal, verbose }

    public let detail: Detail
    /// Every output line is a block; a closed row lays its lines out empty, so opening it is a replace of its item.
    public var toolFoldLines: Int { Int.max }

    // Fonts (cc:55-86, desktop.css:835): the system UI font, and code in Menlo (``mono(_:)``).
    let body = MacAgentPanePresenter.system(14, bold: false)
    let bodyBold = MacAgentPanePresenter.system(14, bold: true)
    let row = MacAgentPanePresenter.system(13, bold: false)
    let label = MacAgentPanePresenter.system(14, bold: false)
    private let inlineCode = MacAgentPanePresenter.mono(13)
    let code = MacAgentPanePresenter.mono(12)
    private let codeItalic = MacAgentPanePresenter.italic(MacAgentPanePresenter.mono(12))
    // `.cv-table`: 0.875 of the chat font; its inline code 0.875 of prose code's 13.
    private let tableFont = MacAgentPanePresenter.system(12.25, bold: false)
    private let tableBold = MacAgentPanePresenter.system(12.25, bold: true)
    private let tableCode = MacAgentPanePresenter.mono(11.375)
    private let headings: [(CTFont, CGFloat)] = [(21, 28), (17.5, 24), (15.75, 22), (14, 22.75), (14, 22.75), (14, 22.75)]
        .map { (MacAgentPanePresenter.system($0.0, bold: true), $0.1) }
    let prose: LineHeight = .fixed(22.75)
    let caption = MacAgentPanePresenter.system(12, bold: false)
    /// A received line's age: React's `--text-caption` (11 px at the chat's default text scale).
    let ageFont = MacAgentPanePresenter.system(11, bold: false)

    /// The theme's selection colour (`--cmux-text-selection`) in light and dark. The host sets it from the pane's own
    /// theme (``setSelectionBase(_:)``), the value its page gets, then redraws with the palette.
    public var selectionBase: (light: RGBA, dark: RGBA) { base.withLock { $0 } }
    private let base: OSAllocatedUnfairLock<(light: RGBA, dark: RGBA)>

    /// `selectionBase` defaults to the default theme's (measured: #ACD9FF light, #3E6289 dark).
    public init(detail: Detail = .normal, selectionBase: (light: RGBA, dark: RGBA)? = nil) {
        self.detail = detail
        base = OSAllocatedUnfairLock(initialState: selectionBase ?? (RGBA(hex: 0xACD9FF), RGBA(hex: 0x3E6289)))
    }

    /// Whether the base changed (the host then refreshes the palette).
    @discardableResult
    public func setSelectionBase(_ new: (light: RGBA, dark: RGBA)) -> Bool {
        base.withLock { state in
            guard state.light != new.light || state.dark != new.dark else { return false }
            state = new
            return true
        }
    }

    public func palette(dark: Bool) -> TranscriptPalette {
        MacAgentPanePalette.palette(dark: dark, selection: dark ? selectionBase.dark : selectionBase.light)
    }

    /// The selection's fill for ends in these items and blocks, as the pane fits it to the surfaces under them: the
    /// page, a prompt bubble (a user item), a card (code, tool output, a diff).
    public func selectionColor(ends: [(item: TranscriptItem, block: BlockKind)]) -> ColorIndex {
        var set = 0
        for end in ends {
            if end.item.role == .user { set |= 2 }
            else if end.block == .codeLine || end.block == .toolLine || end.block == .diffLine { set |= 4 }
            else { set |= 1 }
        }
        return MacAgentPanePalette.selectionIndex(max(set, 1))
    }

    // MARK: Column (cc:60-81)

    struct Column {
        /// A row's edges (`.acpmux-row`): prose, cards and bubbles all start at `left` and end at `right`.
        var left: CGFloat, right: CGFloat
        var proseLeft: CGFloat { left }
        var proseWidth: CGFloat { right - left }
    }

    /// conversation.css: --cv-column clamp(720px, 100%, 800px); --cv-inset max(--cv-edge, (100% - column) / 2); a row
    /// runs from inset + --cv-lead - --cv-lead-outset (8 under 297.5 px of content) to the far inset. --cv-edge 17.5
    /// and --cv-lead 12.5 are measured off the React pane at 2x (a 428 px pane: rows 30 to 410.5).
    func column(_ width: CGFloat) -> Column {
        let edge: CGFloat = 17.5, lead: CGFloat = 12.5, measure = max(720, min(width, 800))
        let inset = max(edge, (width - measure) / 2), outset = min(8, max(0, (297.5 - (width - 2 * inset)) * 1000))
        return Column(left: inset + lead - outset, right: width - inset)
    }

    // MARK: Spacing (transcriptGrid.ts:319-395)

    private enum RowClass { case prompt, prose, line, card }

    private func rowClass(_ role: TranscriptItem.Role, _ kind: TranscriptItem.Kind) -> RowClass {
        if role == .user { return .prompt }
        switch kind {
        case .text: return .prose
        case .thought, .tool, .diff: return detail == .verbose && kind != .thought ? .card : .line
        case .image: return .card
        }
    }

    /// The gap above an item's first block: 32 around a prompt, 0 between steps, 16 between a line and prose or a
    /// card and a line, 24 otherwise; the first row sits 32 below the top (RowFrame THREAD_TOP).
    private func gapAbove(_ item: TranscriptItem, _ context: BlockLayoutContext) -> CGFloat {
        // A card (an error card, a footer) keeps its own room under the row above (MacAgentPaneCards).
        if MacAgentPaneMarks.isCard(item) { return 0 }
        guard let previous = context.previous else { return 32 }
        let above = rowClass(previous.role, previous.kind), this = rowClass(item.role, item.kind)
        // An `Edited` card under its turn's fold sits 16 lower, as a reply does: 35 under the fold's line (React 25 from
        // the line's middle to the card; verify 9fd0e4ac inj-diff-dark).
        if item.kind == .diff, detail == .normal, item.title.hasPrefix("Edited "), above == .line { return 16 }
        switch (above, this) {
        case (.prompt, _), (_, .prompt): return 32
        case (.line, .line): return 0
        case (.line, .prose), (.prose, .line), (.card, .line), (.line, .card): return 16
        default: return 24
        }
    }

    // MARK: Layout

    public func layout(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> LaidBlock {
        let first = block.flags.contains(.firstInItem)
        // Normal detail draws no thought rows (chatDetail.ts:45-108).
        if item.kind == .thought, detail == .normal { return Self.empty }
        // An opened message's words keep their own room under their line (MacAgentPaneMessage).
        if MacAgentPaneMarks.isMessage(item) { return messageBody(block, item: item, col: column(context.width), context: context) }
        let top = first ? gapAbove(item, context) : 0
        let col = column(context.width)
        if item.role == .user { return prompt(block, item: item, top: top, col: col, context: context) }
        switch block.kind {
        case .toolHeader where MacAgentPaneMarks.isHidden(item): return Self.empty
        case .toolHeader where MacAgentPaneMarks.isCard(item): return cardBlock(item, top: top, col: col, context: context)
        case .toolHeader where context.itemLength == 0 && MacAgentPaneMarks.isFold(item):
            return foldRow(item, top: top, col: col, context: context)
        case .toolHeader where item.kind == .diff && detail == .normal && item.title.hasPrefix("Edited "):
            return editCard(item, top: top, col: col, context: context)
        case .toolHeader: return toolRow(item, top: top, col: col, context: context)
        // An opened message's Details: the envelope on the card's left edge (MacAgentPaneMessage).
        case .toolLine where MacAgentPaneMarks.isCard(item), .toolMore where MacAgentPaneMarks.isCard(item):
            return opened(item) ? detailsLine(block, item: item, col: col, context: context) : Self.empty
        case .toolLine, .toolMore: return opened(item) ? outputLine(block, item: item, col: col, context: context) : Self.empty
        case .diffLine where detail == .normal && MacAgentPaneMarks.title(item).hasPrefix("Edited "):
            return opened(item) ? editCardLine(block, item: item, col: col, context: context) : Self.empty
        case .diffLine: return opened(item) ? diffLine(block, item: item, col: col, context: context) : Self.empty
        case .codeLine: return codeLine(block, item: item, top: top, col: col, context: context)
        case .image: return image(item, top: top, col: col, context: context)
        default: return markdown(block, item: item, top: top, col: col, context: context)
        }
    }

    public func estimate(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double {
        if item.kind == .thought && detail == .normal || MacAgentPaneMarks.isHidden(item) { return 0 }
        let first = block.flags.contains(.firstInItem) ? 24.0 : 0
        switch block.kind {
        case .toolHeader: return first + 32
        case .toolLine, .toolMore, .diffLine: return opened(item) ? 18 : 0
        case .codeLine: return 20 + (block.flags.contains(.firstInGroup) ? 45.5 : 0) + (block.flags.contains(.lastInGroup) ? 32 : 0)
        case .image: return first + min(360, max(40, Double(item.imageSize.height)))
        default:
            let columns = Int(max(40, column(context.width).proseWidth / 7.4))
            let lines = TextLayoutEngine.estimatedLines(bytes: Int(block.end - block.start), newlines: 0, columns: columns)
            return first + Double(lines) * 22.75 + 12
        }
    }

    /// A row's lines draw at Verbose, or once the reader opened it.
    private func opened(_ item: TranscriptItem) -> Bool { detail == .verbose || MacAgentPaneMarks.isOpen(item) }

    static let empty = LaidBlock(height: 0, glyphs: [], rects: [], lines: [], text: "", links: [],
                                         linkRanges: [], imageFrame: nil)

    private var markdownStyle: MarkdownTextStyle {
        MarkdownTextStyle(body: body, bold: bodyBold, italic: Self.italic(body), boldItalic: Self.italic(bodyBold),
                          code: inlineCode, text: MacColor.text.index, secondary: MacColor.text.index,
                          link: MacColor.link.index, codeText: MacColor.text.index)
    }

    private func tableStyle(bold: Bool) -> MarkdownTextStyle {
        let base = bold ? tableBold : tableFont
        return MarkdownTextStyle(body: base, bold: tableBold, italic: Self.italic(base), boldItalic: Self.italic(tableBold),
                                 code: tableCode, text: MacColor.text.index, secondary: MacColor.text.index,
                                 link: MacColor.link.index, codeText: MacColor.text.index)
    }

    private var inlineCodeStyle: InlineCodeStyle {
        InlineCodeStyle(background: MacColor.inlineCodeBackground.index, radius: 5, padX: 5, padY: 0.75)
    }

    /// One block's slice of a card (fill `--cv-codeblock-bg`, 1 px inset ring, radius 12): the ring as the outer
    /// shape and the fill inset 1 px on its sides, and on its top and bottom where the card starts and ends.
    func card(_ outer: CGRect, top: Bool, bottom: Bool) -> [PlacedRect] {
        let corners: UInt8 = (top ? 3 : 0) | (bottom ? 12 : 0)
        let inner = CGRect(x: outer.minX + 1, y: outer.minY + (top ? 1 : 0), width: outer.width - 2,
                           height: outer.height - (top ? 1 : 0) - (bottom ? 1 : 0))
        return [PlacedRect(rect: outer, color: MacColor.cardRing.index, radius: corners == 0 ? 0 : 12, corners: corners),
                PlacedRect(rect: inner, color: MacColor.card.index, radius: corners == 0 ? 0 : 11, corners: corners)]
    }

    func finish(_ text: TextLayout, height: CGFloat, rects: [PlacedRect] = [], icons: [PlacedIcon] = [],
                imageFrame: CGRect? = nil, controls: [PlacedControl] = [], imageRadius: CGFloat = 8,
                imageFills: Bool = false, imageOutline: ColorIndex = TranscriptPalette.clear,
                changesAt: Double? = nil, clip: CGFloat = .infinity) -> LaidBlock {
        LaidBlock(height: height, glyphs: text.glyphs, rects: rects + text.rects + underlines(text), icons: icons,
                  lines: text.lines, text: text.string.string, links: text.links, linkRanges: text.linkRanges,
                  imageFrame: imageFrame, controls: controls, imageRadius: imageRadius, imageFills: imageFills,
                  imageOutline: imageOutline, changesAt: changesAt, glyphClipRight: clip)
    }

    /// The pane underlines links (text-decoration: underline): 1 px in the link colour, 2.5 px under the baseline.
    private func underlines(_ text: TextLayout) -> [PlacedRect] {
        var rects: [PlacedRect] = []
        for (range, _) in text.linkRanges {
            for line in text.lines {
                let from = max(range.location, line.range.location)
                let to = min(NSMaxRange(range), NSMaxRange(line.range))
                guard from < to else { continue }
                let x0 = CTLineGetOffsetForStringIndex(line.line, from, nil)
                let x1 = CTLineGetOffsetForStringIndex(line.line, to, nil)
                rects.append(PlacedRect(rect: CGRect(x: line.origin.x + x0, y: line.origin.y + 2.5, width: x1 - x0, height: 1),
                                        color: MacColor.link.index))
            }
        }
        return rects
    }

    /// Markdown blocks (cc:1562-2115): a flex column with a 12 px gap; headings, lists, quotes, rules, tables.
    func markdown(_ block: Block, item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            var gap: CGFloat = block.flags.contains(.lastInItem) ? 0 : 12
            var builder = DisplayBuilder()
            var left = col.proseLeft, width = col.proseWidth, lineHeight = prose
            var rects: [PlacedRect] = []
            var marker: TextLayout?
            switch block.kind {
            case .heading:
                var start = range.lowerBound
                while start < range.upperBound, bytes[start] == 32 || bytes[start] == UInt8(ascii: "#") { start += 1 }
                let (font, height) = headings[max(1, min(6, Int(block.meta))) - 1]
                InlineMarkdown.append(bytes, start..<range.upperBound, style: markdownStyle, base: font,
                                      color: MacColor.text.index, into: &builder)
                lineHeight = .fixed(height)
            case .listItem:
                var start = range.lowerBound
                while start < range.upperBound, bytes[start] == 32 || bytes[start] == 9 { start += 1 }
                var markerEnd = start
                while markerEnd < range.upperBound, bytes[markerEnd] != 32 { markerEnd += 1 }
                // A nested list sits inside its parent's <li>: no gap between the parent and its first child.
                if block.flags.contains(.opensList) { gap = 0 }
                let depth = CGFloat(block.meta)
                left += 28 * (depth + 1)
                width -= 28 * (depth + 1)
                let box = left - 28
                if block.flags.contains(.ordered) {
                    var number = DisplayBuilder()
                    number.append(bytes: bytes, start..<markerEnd, font: bodyBold, color: MacColor.text.index)
                    marker = TextLayoutEngine.layout(number, fonts: context.fonts, left: box + 7, top: top, width: 40,
                                                     lineHeight: prose, wrap: false)
                } else {
                    // A 5 px bullet at (10, 9): filled circle, ring, square by depth (cc:1834-1852).
                    let dot = CGRect(x: box + 10, y: top + 9, width: 5, height: 5)
                    switch Int(block.meta) % 3 {
                    case 0: rects.append(PlacedRect(rect: dot, color: MacColor.text.index, radius: 2.5))
                    case 1: rects.append(PlacedRect(rect: dot, color: TranscriptPalette.clear, radius: 2.5,
                                                    strokeWidth: 1, strokeColor: MacColor.text.index))
                    default: rects.append(PlacedRect(rect: dot, color: MacColor.text.index))
                    }
                }
                InlineMarkdown.append(bytes, min(markerEnd + 1, range.upperBound)..<range.upperBound, style: markdownStyle,
                                      color: MacColor.text.index, into: &builder)
            case .quote:
                var lineStart = range.lowerBound
                while lineStart < range.upperBound {
                    var lineEnd = lineStart
                    while lineEnd < range.upperBound, bytes[lineEnd] != 10 { lineEnd += 1 }
                    var start = lineStart
                    while start < lineEnd, bytes[start] == 32 || bytes[start] == UInt8(ascii: ">") { start += 1 }
                    if lineStart > range.lowerBound { builder.append("\n", font: body, color: MacColor.text.index) }
                    InlineMarkdown.append(bytes, start..<lineEnd, style: markdownStyle, color: MacColor.text.index, into: &builder)
                    lineStart = lineEnd + 1
                }
                left += 21
                width -= 21
            case .rule:
                rects.append(PlacedRect(rect: CGRect(x: col.proseLeft, y: top, width: col.proseWidth, height: 1),
                                        color: MacColor.rule.index))
                return LaidBlock(height: top + 1 + gap, glyphs: [], rects: rects, lines: [], text: "", links: [],
                                 linkRanges: [], imageFrame: nil)
            case .table:
                // `.cv-table-block` margin 6.5 above and 14 below, on top of the column's gap.
                let table = MacAgentPaneTable(regular: tableStyle(bold: false), bold: tableStyle(bold: true),
                                              inlineCode: InlineCodeStyle(background: MacColor.inlineCodeBackground.index,
                                                                          radius: 4, padX: 3, padY: 0.5),
                                              fonts: context.fonts)
                    .layout(bytes, range, left: col.proseLeft, width: col.proseWidth, top: top + 6.5)
                return LaidBlock(height: table.bottom + 14 + gap, glyphs: table.glyphs, rects: table.rects,
                                 lines: table.lines, text: table.text, links: table.links, linkRanges: table.linkRanges,
                                 imageFrame: nil)
            default:
                InlineMarkdown.append(bytes, range, style: markdownStyle, color: MacColor.text.index, into: &builder)
            }
            let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: width,
                                               lineHeight: lineHeight, wrap: true, inlineCode: inlineCodeStyle)
            if block.kind == .quote {
                rects.append(PlacedRect(rect: CGRect(x: col.proseLeft, y: top, width: 3.5, height: text.bottom - top),
                                        color: MacColor.strongRule.index, radius: 2))
            }
            var laid = text
            if let marker { laid.glyphs += marker.glyphs }
            return finish(laid, height: text.bottom + gap, rects: rects)
        }
    }

    /// The prompt bubble (cc:392-435): right-aligned, at most 70 % of the column, padding 10/16, radius 12, the
    /// text at 14 % over the page, plain text (pre-wrap). A prompt of several blocks draws one bubble across them.
    private func prompt(_ block: Block, item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let first = block.flags.contains(.firstInItem), last = block.flags.contains(.lastInItem)
        let maxText = (col.right - col.left) * 0.7 - 32
        var textWidth = maxText
        if let whole = context.itemText {
            var all = DisplayBuilder()
            whole.withUnsafeBufferPointer { all.append(bytes: $0, 0..<$0.count, font: body, color: MacColor.text.index) }
            // CSS shrink-to-fit: the bubble is as wide as its longest unwrapped line, up to its 70 % share; a prompt
            // that wraps fills the share (its widest wrapped line is narrower than the bubble).
            textWidth = min(maxText, ceil(TextLayoutEngine.layout(all, fonts: context.fonts, left: 0, top: 0, width: maxText,
                                                                  lineHeight: prose, wrap: false).maxLineWidth))
        }
        let bubbleLeft = col.right - textWidth - 32
        // 10 above and below a 22.75 line: the React bubble's 43 px for one line (measured at 2x).
        let padTop: CGFloat = first ? 10 : 0
        var builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            // A prompt not written in Markdown is the text as typed (PromptText.tsx `cv-user__typed`).
            if block.flags.contains(.literal) {
                builder.append(bytes: bytes, range, font: body, color: MacColor.text.index)
            } else {
                InlineMarkdown.append(bytes, range, style: markdownStyle, color: MacColor.text.index, into: &builder)
            }
        }
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: bubbleLeft + 16, top: top + padTop,
                                           width: textWidth + 1, lineHeight: prose, inlineCode: inlineCodeStyle)
        // A blank line between blocks of the prompt's text (pre-wrap); none between lines of one list or fence.
        let joined = block.kind == .codeLine || block.kind == .listItem || block.kind == .table
        let bottom = text.bottom + (last ? 10 : (joined ? 0 : 22.75))
        let corners: UInt8 = (first ? 3 : 0) | (last ? 12 : 0)
        let bubble = PlacedRect(rect: CGRect(x: bubbleLeft, y: top, width: textWidth + 32, height: bottom - top),
                                color: MacColor.bubble.index, radius: corners == 0 ? 0 : 12, corners: corners)
        var shown = text
        // The timestamp line over the turn (DateLine.tsx, `.cv-date-line`): 14/20 muted, centred across the column in
        // the gap over the bubble. Glyphs only, so copy and VoiceOver skip it as the pane's chrome.
        if first, item.title.hasPrefix(MacAgentPaneMarks.date) {
            var date = DisplayBuilder()
            date.append(String(item.title.dropFirst()), font: body, color: MacColor.muted.index)
            let width = TextLayoutEngine.layout(date, fonts: context.fonts, left: 0, top: 0, width: 600, lineHeight: .fixed(20),
                                                wrap: false).maxLineWidth
            shown.glyphs += TextLayoutEngine.layout(date, fonts: context.fonts, left: ((col.left + col.right - width) / 2).rounded(),
                                                    top: top / 2 - 10, width: width + 1, lineHeight: .fixed(20), wrap: false).glyphs
        }
        return finish(shown, height: bottom, rects: [bubble])
    }

    /// A fenced code line (cc:2119-2340): one card per fence, radius 12, the card fill and a 1 px ring; a labelled
    /// fence has a 45.5 px header (brackets icon, language, Wrap and Copy); 12/20 Menlo, unwrapped, 21 px in.
    func codeLine(_ block: Block, item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let firstLine = block.flags.contains(.firstInGroup), lastLine = block.flags.contains(.lastInGroup)
        let language = CodeLanguage(rawValue: block.meta) ?? .plain
        let header: CGFloat = firstLine ? (language == .plain ? 13 : 45.5) : 0
        var builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            var at = range.lowerBound
            for (token, role) in MacAgentPaneSyntax.tokens(bytes, range, language: language) {
                if token.lowerBound > at { builder.append(bytes: bytes, at..<token.lowerBound, font: code, color: MacColor.codeText.index) }
                builder.append(bytes: bytes, token, font: role == .comment ? codeItalic : code,
                               color: MacAgentPanePalette.syntax(role).index)
                at = token.upperBound
            }
            if range.upperBound > at { builder.append(bytes: bytes, at..<range.upperBound, font: code, color: MacColor.codeText.index) }
            if range.isEmpty { builder.append(" ", font: code, color: MacColor.codeText.index) }
        }
        // Measured at 2x: the pane's code ink starts 21.5 in from the card, its header icon 22.5 and language 47.5.
        let wraps = item.title == MacAgentPaneMarks.wrapped
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 20.5, top: top + header,
                                           width: col.right - col.left - 34, lineHeight: .fixed(20), wrap: wraps)
        // Unwrapped, a long line is cut mid-glyph at the card's ring, as React's scroll box (body margin-right 1) cuts it.
        if !wraps { text.glyphs.removeAll { CGFloat($0.x) >= col.right - 1 } }
        let cardBottom = text.bottom + (lastLine ? 13 : 0)
        let height = cardBottom + (lastLine ? 19 + (block.flags.contains(.lastInItem) ? 0 : 12) : 0)
        let rects = card(CGRect(x: col.left, y: top, width: col.right - col.left, height: cardBottom - top),
                         top: firstLine, bottom: lastLine)
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        if firstLine, language != .plain {
            var name = DisplayBuilder()
            name.append(Self.languageLabel(Self.fenceTag(item.text, at: Int(block.extra)) ?? Self.languageName(language)),
                        font: label, color: MacColor.codeText.index)
            let title = TextLayoutEngine.layout(name, fonts: context.fonts, left: col.left + 46.5, top: top + 12.75,
                                                width: 300, lineHeight: .fixed(20), wrap: false)
            text.glyphs += title.glyphs
            icons.append(PlacedIcon(rect: CGRect(x: col.left + 21, y: top + 14.75, width: 16, height: 16),
                                    name: MacAgentPaneMarks.icon("code"), color: MacColor.codeText.index))
            let copy = CGRect(x: col.right - 18 - 21, y: top + 14.75, width: 16, height: 16)
            let wrap = copy.offsetBy(dx: -34, dy: 0)
            icons.append(PlacedIcon(rect: copy, name: MacAgentPaneMarks.icon("action.copy"), color: MacColor.codeActions.index))
            // Wrap lines on is the glyph at full ink (`aria-pressed`), never a fill.
            icons.append(PlacedIcon(rect: wrap, name: MacAgentPaneMarks.icon("text.wrap"),
                                    color: wraps ? MacColor.text.index : MacColor.codeActions.index))
            // The fence's opening offset in its message (`extra`; a snapshot rebases `start` to the block).
            // `cornerAction()`: a 26 px button around each 16 px glyph, radius 6, the pane's hover and pressed fills.
            controls.append(PlacedControl(rect: copy.insetBy(dx: -5, dy: -5), action: "copy-code:\(block.extra)",
                                          label: "Copy", radius: 6, hover: MacColor.controlHover.index,
                                          pressed: MacColor.controlPressed.index))
            controls.append(PlacedControl(rect: wrap.insetBy(dx: -5, dy: -5), action: "wrap", label: "Wrap lines", radius: 6,
                                          hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index))
        }
        return finish(text, height: height, rects: rects, icons: icons, controls: controls, clip: wraps ? .infinity : col.right - 1)
    }

    /// A tool or edit row (ToolRow.tsx, cc:4125-6470): 32 px, a 16 px glyph, then the label ("Ran cargo test",
    /// "Edited layout.rs", "Read screenshot.png") at 13/20 in the activity color; a failed call says so in red.
    private func toolRow(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var builder = DisplayBuilder()
        let (verb, icon) = Self.rowLabel(item)
        builder.append(verb, font: row, color: item.status == .running ? MacColor.muted.index : MacColor.activity.index)
        if item.status == .failed { builder.append("  failed", font: row, color: MacColor.failure.index) }
        var rects: [PlacedRect] = []
        var rowTop = top
        if detail == .verbose, item.kind == .diff {
            // The opened edit card's header (cc:2419-2538): margin 4 0 8, 32 px, the card fill and ring.
            rowTop += 4
            rects += card(CGRect(x: col.left, y: rowTop, width: col.right - col.left, height: 32), top: true, bottom: false)
        }
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.proseLeft + 24, top: rowTop + 6,
                                           width: col.proseWidth - 24, lineHeight: .fixed(20), wrap: false)
        var icons = [PlacedIcon(rect: CGRect(x: col.proseLeft, y: rowTop + 8, width: 16, height: 16),
                                name: MacAgentPaneMarks.icon(icon), color: MacColor.activity.index)]
        // A row with output opens and closes on a press (ToolRow.tsx: the row is its disclosure button).
        var controls: [PlacedControl] = []
        // A call that returned an image (a read of a picture): a 34 x 24 chip at the row's edge, the picture itself
        // (at most 320 wide, 4 above and 8 below) once the row opens (ToolVisualPreview.tsx, ToolRow.tsx ToolImages).
        let picture = item.imageSize.width > 0 && item.imageSize.height > 0
        let shell = MacAgentPaneMarks.shell(item)
        var height = rowTop + 32
        var imageFrame: CGRect?
        var glyphs: [PlacedGlyph] = []
        if let shell, opened(item) {
            let card = shellCard(command: shell.command, rowBottom: height, hasOutput: context.itemLength > 0,
                                 col: col, context: context)
            height = card.height
            glyphs = card.glyphs
            rects += card.rects
            icons += card.icons
            controls += card.controls
        } else if picture, opened(item) {
            let width = min(320, col.proseWidth, item.imageSize.width)
            imageFrame = CGRect(x: col.proseLeft, y: height + 4, width: width, height: width * item.imageSize.height / item.imageSize.width)
            height = (imageFrame?.maxY ?? height) + 8
        } else if picture {
            // `.cv-tool-visual`: the picture covers the whole 34 x 24 chip (`object-fit: cover`), not inset by its ring
            // (verify 9fd0e4ac chip-zoom); its corners are the loaded picture's own `--cv-media-radius` 8, inside the
            // chip's 4 (chips.css `.cv-thumb--sized .cv-thumb__img`; verify 7ca739aa chip-image-zoom: Metal drew 4),
            // its 1 px outline over it (`mediaOutline`; verify on 558bb23: the ring under the picture drew the chip a
            // pixel larger, rounder and higher, unlined). 4 under the row's top: 6 over the name's ink, as React (cmux23).
            imageFrame = CGRect(x: col.right - 34, y: rowTop + 4, width: 34, height: 24)
        }
        if context.itemLength > 0 || picture || shell != nil, detail == .normal {
            let open = MacAgentPaneMarks.isOpen(item)
            icons.append(PlacedIcon(rect: CGRect(x: col.proseLeft + 24 + text.maxLineWidth + 6, y: rowTop + 11, width: 10, height: 10),
                                    name: MacAgentPaneMarks.icon(open ? "disclosure.expanded" : "disclosure.collapsed"),
                                    color: MacColor.muted.index))
            controls.append(PlacedControl(rect: CGRect(x: col.proseLeft - 4, y: rowTop + 2, width: text.maxLineWidth + 48, height: 28),
                                          action: "toggle", label: verb, radius: 6, hover: MacColor.controlHover.index,
                                          pressed: MacColor.controlPressed.index))
        }
        // The chip crops to cover at the picture's radius 8; the opened picture keeps its shape at `.cv-thumb`'s 10.
        let chip = picture && !opened(item)
        text.glyphs += glyphs
        return finish(text, height: height, rects: rects, icons: icons, imageFrame: imageFrame, controls: controls,
                      imageRadius: chip ? 8 : 10, imageFills: chip, imageOutline: chip ? MacColor.mediaOutline.index : TranscriptPalette.clear)
    }

    /// A finished turn's fold (the Mac mapping's `Worked for Ns` row, `.acpmux-turnSummary`): 14 px muted text at the
    /// prose edge, a chevron when it hides tool work, and a 1 px rule 28.5 px below the line's top across the column
    /// (measured off the React pane at 2x). Its height stops at 19 so the reply below lands 35 px under it.
    private func foldRow(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var builder = DisplayBuilder()
        builder.append(MacAgentPaneMarks.title(item), font: body, color: MacColor.muted.index)
        // 4 more than the 32 under a prompt: the React row's own top padding (measured: 36 from the bubble).
        // A turn another agent's message started has no bubble: its fold keeps a turn's room under the footer above
        // (React 57 from the footer's buttons to the fold's line, against 28; verify ea00197c agentmsg-4).
        let top = top + (context.previous?.role == .user ? 4 : 0)
            + (MacAgentPaneMarks.isUnprompted(item) && context.previous != nil ? 29 : 0)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.proseLeft, top: top,
                                           width: col.proseWidth, lineHeight: prose, wrap: false)
        // The fold opens when it hides work (`foldEmpty` draws no chevron and no button: TurnRows.tsx WorkedFor).
        let folds = item.status == .completed
        let open = MacAgentPaneMarks.isOpen(item)
        let icons = folds
            ? [PlacedIcon(rect: CGRect(x: col.proseLeft + text.maxLineWidth + 5, y: top + 6.5, width: 10, height: 10),
                          name: MacAgentPaneMarks.icon(open ? "disclosure.expanded" : "disclosure.collapsed"),
                          color: MacColor.muted.index)]
            : []
        let controls = folds
            ? [PlacedControl(rect: CGRect(x: col.proseLeft, y: top, width: text.maxLineWidth + 15, height: 22.75),
                             action: "toggle", label: MacAgentPaneMarks.title(item), radius: 4)]
            : []
        // A failed turn's fold has no rule under it while its error card follows it (measured off the pane), only
        // opened over its work; nor has a closed fold of a turn with no reply (`data-alone`: the rule shows once it opens).
        let failed = MacAgentPaneMarks.title(item).hasPrefix("Failed after ")
        let ruled = failed ? folds && open : open || !MacAgentPaneMarks.isAlone(item)
        let rules = !ruled ? [] : [
            PlacedRect(rect: CGRect(x: col.proseLeft, y: top + 28.5, width: col.right - col.proseLeft, height: 1),
                       color: MacColor.rule.index),
        ]
        // Opened, its first row's line sits 40 under the fold's (measured off the pane at 1x), 17 more than closed.
        return finish(text, height: top + 19 + (folds && open ? 17 : 0), rects: rules, icons: icons, controls: controls)
    }

    /// An opened tool's output (cc:5136-5152): a card, 12/18 Menlo in the muted color, 12 px in.
    private func outputLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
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
        let last = block.flags.contains(.lastInItem)
        let shell = MacAgentPaneMarks.shell(item)
        let wraps = shell.map { !$0.table != $0.flipped } ?? true
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 12, top: 0, width: col.right - col.left - 24,
                                           lineHeight: .fixed(18), wrap: wraps, hanging: Self.hanging(code))
        // Unwrapped, a long line stops at the card's padding (React scrolls it sideways).
        if !wraps { text.glyphs.removeAll { CGFloat($0.x) > col.right - 20 } }
        if shell != nil { return shellOutputLine(text, last: last, col: col) }
        let slice = card(CGRect(x: col.left, y: 0, width: col.right - col.left, height: text.bottom + (last ? 8 : 0)),
                         top: false, bottom: last)
        return finish(text, height: text.bottom + (last ? 16 : 0), rects: slice)
    }

    /// An opened edit's line (EditDiff.tsx, diffTheme.ts): 12/18 Menlo, a tinted row and a side bar for added and
    /// removed lines (no +/- characters), a 24 px muted separator for a hunk; file headers are the card's header.
    private func diffLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            let mark = range.isEmpty ? UInt8(ascii: " ") : bytes[range.lowerBound]
            let header = range.count >= 3 && (bytes[range.lowerBound + 1] == mark) && (mark == UInt8(ascii: "+") || mark == UInt8(ascii: "-"))
            if header { return Self.empty }
            let last = block.flags.contains(.lastInItem)
            var builder = DisplayBuilder()
            var tint: MacColor?, ink = MacColor.codeText, bar: MacColor?
            var lineHeight: CGFloat = 18
            switch mark {
            case UInt8(ascii: "+"): tint = .diffAddLine; ink = .diffAddText; bar = .diffAddText
            case UInt8(ascii: "-"): tint = .diffDeleteLine; ink = .diffDeleteText; bar = .diffDeleteText
            case UInt8(ascii: "@"): ink = .muted; lineHeight = 24
            default: break
            }
            // The +, - or space mark is drawn as the tint and bar; a hunk header (@@) keeps its whole text.
            let body = range.isEmpty || mark == UInt8(ascii: "@") ? range : (range.lowerBound + 1)..<range.upperBound
            // Each line's code in its file's colours over the line's tint (React's diff renderer, EditDiff.tsx).
            if mark == UInt8(ascii: "@") { builder.append(bytes: bytes, body, font: code, color: ink.index) }
            else { appendSyntax(bytes, body, language: Self.language(path: Self.diffPath(item.text)), into: &builder) }
            let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 12, top: 0,
                                               width: col.right - col.left - 24, lineHeight: .fixed(lineHeight), wrap: false)
            let height = text.bottom
            var rects = card(CGRect(x: col.left, y: 0, width: col.right - col.left, height: height + (last ? 8 : 0)),
                             top: false, bottom: last)
            if let tint { rects.append(PlacedRect(rect: CGRect(x: col.left + 1, y: 0, width: col.right - col.left - 2, height: height), color: tint.index)) }
            if let bar { rects.append(PlacedRect(rect: CGRect(x: col.left + 1, y: 0, width: 2, height: height), color: bar.index)) }
            return finish(text, height: height + (last ? 16 : 0), rects: rects)
        }
    }

    /// A tool image (cc:4962-4989; chips.css:527-547): at most 320 wide and 360 tall, radius 8, a 1 px outline.
    private func image(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let size = item.imageSize
        let scale = size.width > 0 && size.height > 0 ? min(1, 320 / size.width, 360 / size.height) : 1
        let frame = CGRect(x: col.proseLeft, y: top, width: max(40, size.width * scale), height: max(40, size.height * scale))
        let rects = [PlacedRect(rect: frame, color: ColorRole.imageFill.rawValue, radius: 8, strokeWidth: 1,
                                strokeColor: MacColor.imageOutline.index)]
        let name = String(decoding: item.text, as: UTF8.self)
        return LaidBlock(height: frame.maxY, glyphs: [], rects: rects, lines: [], text: name, links: [], linkRanges: [],
                         imageFrame: frame)
    }

    // MARK: Helpers

    static func rowLabel(_ item: TranscriptItem) -> (String, String) {
        var title = MacAgentPaneMarks.title(item)
        if item.kind == .diff {
            let file = title.hasPrefix("Edit ") ? String(title.dropFirst(5)) : title
            return ("Edited " + (file as NSString).lastPathComponent, "action.edit")
        }
        // A shell call: the mapping's words for what it did (commandActions.ts), a shell read with the book.
        if let shell = MacAgentPaneMarks.shell(item) {
            return (shell.label, shell.label.hasPrefix("Read ") ? "tool.read" : "tool.shell")
        }
        if title.hasPrefix("Run `"), title.hasSuffix("`") { title = String(title.dropFirst(5).dropLast()) ; return ("Ran " + title, "tool.shell") }
        if title.hasPrefix("Read ") { return (title, "tool.read") }
        return (title.isEmpty ? "Tool" : title, "tool.group")
    }

    /// The fence tag a language came from when the opening line is out of reach (codeBlockModel.ts spells it).
    static func languageName(_ language: CodeLanguage) -> String {
        switch language {
        case .plain: return "text"
        case .rust: return "rust"
        case .swift: return "swift"
        case .typescript: return "typescript"
        case .python: return "python"
        case .shell: return "sh"
        case .json: return "json"
        case .go: return "go"
        case .c: return "c"
        }
    }

    /// The header label for a fence tag (codeBlockModel.ts `languageLabel`): a known tag's name, else the tag as typed.
    static func languageLabel(_ tag: String) -> String {
        switch tag {
        case "text", "txt": return "Plain text"
        case "python", "py": return "Python"
        case "json": return "JSON"
        case "diff": return "Diff"
        case "ts", "typescript": return "TypeScript"
        case "js", "javascript": return "JavaScript"
        case "swift": return "Swift"
        case "sh", "bash": return "Shell"
        case "html", "htm": return "HTML"
        case "svg": return "SVG"
        case "markdown", "md": return "Markdown"
        default: return tag
        }
    }

    /// The tag on the fence line opening at `offset` in `text` (its first word after the ``` or ~~~), if any.
    static func fenceTag(_ text: [UInt8], at offset: Int) -> String? {
        guard offset >= 0, offset < text.count else { return nil }
        var at = offset
        while at < text.count, text[at] == 0x20 { at += 1 }
        let marker = at < text.count ? text[at] : 0
        guard marker == 0x60 || marker == 0x7E else { return nil }
        while at < text.count, text[at] == marker { at += 1 }
        while at < text.count, text[at] == 0x20 { at += 1 }
        var end = at
        while end < text.count, text[end] != 0x20, text[end] != 0x0A, text[end] != 0x0D, text[end] != 0x7B { end += 1 }
        return end > at ? String(decoding: text[at..<end], as: UTF8.self) : nil
    }

    static func system(_ size: CGFloat, bold: Bool) -> CTFont {
        #if os(macOS)
        return NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #else
        return UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #endif
    }

    /// The pane's code face (`--cv-mono`): the terminal's family the host sends, which is "Menlo" when it names none
    /// (appearance.ts `codeFontFamily`); SF Mono is only a fallback there, so Menlo's advances set where lines wrap
    /// (verifier on 558bb23: SF Mono drew 61 characters 450 px wide where React drew 439).
    static func mono(_ size: CGFloat) -> CTFont {
        let menlo = CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
        if (CTFontCopyPostScriptName(menlo) as String) == "Menlo-Regular" { return menlo }
        #if os(macOS)
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
        #else
        return UIFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
        #endif
    }

    private static func italic(_ font: CTFont) -> CTFont {
        CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitItalic, .traitItalic) ?? font
    }
}
