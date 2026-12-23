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
    public var trimsFences: Bool { true }
    public var snapsEdges: Bool { true }
    public var stopsEndWords: Bool { true }

    // Fonts (cc:55-86, desktop.css:835): the system UI font, and code in the page's family (``MacCodeFaces``).
    let body = MacAgentPanePresenter.system(14, bold: false)
    let bodyBold = MacAgentPanePresenter.system(14, bold: true)
    let row = MacAgentPanePresenter.system(13, bold: false)
    let label = MacAgentPanePresenter.system(14, bold: false)
    // `.cv-table`: 0.875 of the chat font; its inline code 0.875 of prose code's 13.
    /// A table's digits are all one width (`font-variant-numeric: tabular-nums`).
    let tableFont = MacAgentPanePresenter.tabular(12.25, bold: false)
    private let tableBold = MacAgentPanePresenter.tabular(12.25, bold: true)
    private let headings: [(CTFont, CGFloat)] = [(21, 28), (17.5, 24), (15.75, 22), (14, 22.75), (14, 22.75), (14, 22.75)]
        .map { (MacAgentPanePresenter.system($0.0, bold: true), $0.1) }
    let prose: LineHeight = .page(22.75)
    let caption = MacAgentPanePresenter.system(12, bold: false)
    /// The browser's own fixed font, where a rule names none.
    let fixed = MacAgentPanePresenter.mono(12)
    /// A received line's age: React's `--text-caption` (11 px at the chat's default text scale).
    let ageFont = MacAgentPanePresenter.system(11, bold: false)
    /// When a message was sent: figures of one width (conversation.css `.cv-user__time`, `.cv-turn-time`).
    let timeFont = MacAgentPanePresenter.tabular(11, bold: false)
    /// "3 new messages", beside a turn's line and as large (unread.css `.cv-since__tag`).
    let sinceFont = MacAgentPanePresenter.tabular(14, bold: false)

    /// The theme's selection colour (`--cmux-text-selection`) in light and dark. The host sets it from the pane's own
    /// theme (``setSelectionBase(_:)``), the value its page gets, then redraws with the palette.
    public var selectionBase: (light: RGBA, dark: RGBA) { base.withLock { $0 } }
    private let base: OSAllocatedUnfairLock<(light: RGBA, dark: RGBA)>

    /// The room under the chat's last row: the page's own to its foot, its composer's band in it (measured, 146), for a
    /// view as tall as the page. A view that ends at the composer's top sets ``roomOverComposer`` before it is laid out
    /// at that size: the band (88 at rest) is not in it. Rows laid out before a change keep theirs until a new width.
    public var footRoom: CGFloat {
        get { foot.withLock { $0 } }
        set { foot.withLock { $0 = newValue } }
    }
    private let foot = OSAllocatedUnfairLock<CGFloat>(initialState: MacAgentPanePresenter.roomOverPageFoot)
    public static let roomOverPageFoot: CGFloat = 146
    public static let roomOverComposer: CGFloat = 58

    /// The page's zoom: its column keeps its width on screen, so it is this much narrower in the page's own pixels. Set before the
    /// view is laid out at it.
    public var zoom: CGFloat {
        get { zoomed.withLock { $0 } }
        set { zoomed.withLock { $0 = newValue } }
    }
    private let zoomed = OSAllocatedUnfairLock<CGFloat>(initialState: 1)

    /// The corner of every button the page draws (`--ds-radius-control`), the app's own: a person can change it. Set before the
    /// rows are laid out.
    public var buttonCorner: CGFloat {
        get { rounding.withLock { $0 } }
        set { rounding.withLock { $0 = newValue } }
    }
    private let rounding = OSAllocatedUnfairLock<CGFloat>(initialState: 9)

    /// How wide the lines of the context opened last are, by its row (MacAgentPaneChief).
    let shownWidth = OSAllocatedUnfairLock<(key: String, width: CGFloat)?>(initialState: nil)

    /// The code font and the column the page has (MacAgentPaneLook).
    let worn = OSAllocatedUnfairLock(initialState: MacCodeFaces())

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
        var palette = MacAgentPanePalette.palette(dark: dark, selection: dark ? selectionBase.dark : selectionBase.light, theme: themes.withLock { $0[dark] })
        palette.paints = paints.withLock { $0 }
        return palette
    }

    /// The colours of the rows the page laid out (``RowFace``), as it numbers them.
    private let paints = OSAllocatedUnfairLock<[RGBA]>(initialState: [])

    /// Whether they changed (the host then refreshes the palette).
    @discardableResult
    public func setPaints(_ new: [RGBA]) -> Bool {
        paints.withLock { paints in
            guard paints != new else { return false }
            paints = new
            return true
        }
    }

    /// The colours of the theme the pane's page has, one set for light and one for dark, once it told them.
    private let themes = OSAllocatedUnfairLock<[Bool: MacPageColors]>(initialState: [:])

    /// Whether they changed (the host then refreshes the palette).
    @discardableResult
    public func setColors(_ new: MacPageColors) -> Bool {
        themes.withLock { themes in
            guard themes[new.dark] != new else { return false }
            themes[new.dark] = new
            return true
        }
    }

    /// The selection's fill for ends in these items and blocks, as the pane fits it to the surfaces under them: the
    /// page, a prompt bubble (a user item), a card (code, tool output, a diff).
    public func selectionColor(ends: [(item: TranscriptItem, block: BlockKind)]) -> ColorIndex {
        var set = 0
        for end in ends {
            if end.item.role == .user { set |= 2 }
            // A call's lines are in its card, whatever they are; an opened thought's are on the page.
            else if end.item.kind == .tool, end.block != .toolHeader { set |= MacAgentPanePageRow(end.item)?.thought == true ? 1 : 4 }
            else if end.block == .codeLine || end.block == .diffLine { set |= 4 }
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

    /// conversation.css: --cv-column clamp(720px, 100%, 800px), both over the zoom (chatDisplay.ts sets another width); --cv-inset max(--cv-edge, (100% - column) / 2); a row
    /// runs from inset + --cv-lead - --cv-lead-outset (8 under 297.5 px of content) to the far inset. --cv-edge is
    /// `--grid-icon-box` (16); --cv-lead puts a row's 16 px icon box under the composer's + (its center 22 in): 14.
    func column(_ width: CGFloat) -> Column {
        let edge: CGFloat = 16, lead: CGFloat = 14, zoom = zoom, most = worn.withLockUnchecked { $0.most }, least = min(720, most)
        let measure = most > 0 ? max(least / zoom, min(width, most / zoom)) : width
        let inset = max(edge, (width - measure) / 2), outset = min(8, max(0, (297.5 - (width - 2 * inset)) * 1000))
        return Column(left: inset + lead - outset, right: width - inset)
    }

    /// The column `item` draws in.
    func column(_ item: TranscriptItem, _ context: BlockLayoutContext) -> Column {
        let col = column(context.width)
        return item.indent > 0 ? Column(left: col.left + item.indent, right: col.right) : col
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
    func gapAbove(_ item: TranscriptItem, _ context: BlockLayoutContext) -> CGFloat {
        // A card (an error card, a footer) keeps its own room under the row above (MacAgentPaneCards).
        if MacAgentPaneMarks.isCard(item) { return 0 }
        guard let previous = context.previous else { return 32 }
        let above = rowClass(previous.role, previous.kind), this = rowClass(item.role, item.kind)
        // An `Edited` card under its turn's fold sits 16 lower, as a reply does: 35 under the fold's line (React 25 from
        // the line's middle to the card; verify 9fd0e4ac inj-diff-dark).
        if item.kind == .diff, detail == .normal, MacAgentPaneMarks.isEdit(item), above == .line { return 16 }
        switch (above, this) {
        // A turn's line begins 4 down its row (measured: 36 under the bubble), which a page's own gap to that row counts already.
        case (.prompt, _) where MacAgentPanePageRow(item)?.kind == .head || context.itemLength == 0 && MacAgentPaneMarks.isFold(item): return 36
        case (.prompt, _), (_, .prompt): return 32
        case (.line, .line): return 0
        case (.line, .prose), (.prose, .line), (.card, .line), (.line, .card): return 16
        default: return 24
        }
    }

    /// The page's own room over its first row (RowFrame `THREAD_TOP`).
    public var pageHead: Double { 32 }

    public func head(of item: TranscriptItem, context: BlockLayoutContext) -> Double {
        let title = MacAgentPaneMarks.split(item.title)
        var plain = item
        plain.title = title.title
        return Double(room(over: plain, title, context))
    }

    /// The room over `item`, whose title was `title`: the gap its kind has under the row above, and what the title adds; or what
    /// the title says and no more. A chat's first row has the page's own.
    func room(over item: TranscriptItem, _ title: (room: Double, whole: Bool, title: String), _ context: BlockLayoutContext) -> CGFloat {
        title.whole && context.previous != nil ? CGFloat(title.room) : gapAbove(item, context) + CGFloat(title.room)
    }

    // MARK: Layout

    public func layout(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> LaidBlock {
        let title = MacAgentPaneMarks.split(item.title)
        guard title.title.utf8.count != item.title.utf8.count else { return tipped(laid(block, item: item, title, context: context), block, item) }
        var plain = item
        plain.title = title.title
        return tipped(laid(block, item: plain, title, context: context), block, item)
    }

    /// `laid` with the item's tooltip on its line's words.
    private func tipped(_ laid: LaidBlock, _ block: Block, _ item: TranscriptItem) -> LaidBlock {
        guard !item.tip.isEmpty, block.flags.contains(.firstInItem), let line = laid.lines.first else { return laid }
        let width = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
        return laid.with(height: laid.height, tips: [PlacedTip(rect: CGRect(x: line.origin.x, y: line.top, width: width, height: line.bottom - line.top), words: item.tip)])
    }

    private func laid(_ block: Block, item: TranscriptItem, _ title: (room: Double, whole: Bool, title: String), context: BlockLayoutContext) -> LaidBlock {
        let first = block.flags.contains(.firstInItem)
        // Normal detail draws no thought rows (chatDetail.ts:45-108).
        if item.kind == .thought, detail == .normal { return Self.empty }
        // An opened message's words keep their own room under their line (MacAgentPaneMessage).
        if MacAgentPaneMarks.isMessage(item) { return messageBody(block, item: item, col: column(item, context), context: context) }
        let top = first ? room(over: item, title, context) : 0
        let col = column(item, context)
        if item.role == .user { return prompt(block, item: item, top: top, col: col, context: context) }
        if let face = item.face, block.kind == .toolHeader {
            let air = Self.foldAir(item, page: MacAgentPanePageRow(item), holds: true)
            return pictured(faceRow(face, top: top, context: context), item, top: top, air: air, col: col, context: context)
        }
        if item.isRoom { return Self.room(CGRect(x: col.left, y: top, width: col.right - col.left, height: item.imageSize.height)) }
        switch block.kind {
        case .toolHeader where MacAgentPaneMarks.isHidden(item): return Self.empty
        case .toolHeader where MacAgentPaneMarks.isCard(item):
            return footerWords(cardBlock(item, top: top, col: col, context: context), item, col: col, context: context)
        case .toolHeader where context.itemLength == 0 && MacAgentPaneMarks.isFold(item):
            return foldRow(item, page: nil, top: top, col: col, context: context)
        case .toolHeader where detail == .normal && MacAgentPaneMarks.isEdit(item):
            return editCard(item, top: top, col: col, context: context)
        case .toolHeader where MacAgentPaneMarks.isFile(item): return fileCard(item, top: top, col: col, context: context)
        case .toolHeader:
            guard let page = MacAgentPanePageRow(item) else { return toolRow(item, page: nil, top: top, col: col, context: context) }
            return pageRow(item, page, top: top, col: col, context: context)
        case .toolLine where MacAgentPanePageRow(item)?.thought == true:
            return opened(item) ? thoughtLine(block, item: item, col: col, context: context) : Self.empty
        // An opened message's Details, and what came with the Chief's prompt.
        case .toolLine where MacAgentPaneMarks.isCard(item), .toolMore where MacAgentPaneMarks.isCard(item):
            guard opened(item), let card = plainCard(item, context) else { return Self.empty }
            return plainLine(block, item: item, in: card, context: context)
        case _ where item.kind == .tool:
            let page = MacAgentPanePageRow(item)
            if page?.kind == .found { return foundLine(block, item: item, col: col, context: context) }
            if let page, page.kind == .field { return fieldLine(block, item: item, page: page, col: col, context: context) }
            if let part = page?.part, part != .output { return partLine(block, item: item, part: part, col: col, context: context) }
            return opened(item) ? outputLine(block, item: item, col: col, context: context) : Self.empty
        case .diffLine where MacAgentPaneMarks.isFile(item) || detail == .normal && MacAgentPaneMarks.isEdit(item):
            return opened(item) ? editCardLine(block, item: item, col: col, context: context) : Self.empty
        case .diffLine: return opened(item) ? diffLine(block, item: item, col: col, context: context) : Self.empty
        case .image: return image(item, top: top, col: col, context: context)
        default: return reply(block, item: item, top: top, col: col, context: context)
        }
    }

    /// A block of a message's words: as the page parsed it, or its Markdown read here.
    func reply(_ block: Block, item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        if let leaf = item.leaf(of: block) { return rich(block, leaf, item: item, top: top, col: col, context: context) }
        return block.kind == .codeLine ? codeLine(block, item: item, top: top, col: col, context: context)
            : markdown(block, item: item, top: top, col: col, context: context)
    }

    public func estimate(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double {
        if item.kind == .thought && detail == .normal || MacAgentPaneMarks.isHidden(item) { return 0 }
        let first = block.flags.contains(.firstInItem) ? 24.0 : 0
        let shown = block.kind == .toolHeader && opened(item) ? shotsHeight(item.pictures, width: column(item, context).proseWidth, context: context) : 0
        if let face = item.face, block.kind == .toolHeader { return first + face.h + shown }
        if item.isRoom { return first + Double(item.imageSize.height) }
        if item.kind == .tool, let page = MacAgentPanePageRow(item), page.kind == .field || page.kind == .result || page.kind == .found {
            if page.kind == .found { return estimateFound(block, item: item, page: page, context: context) }
            return estimateDetail(block, item: item, page: page, context: context)
        }
        if let leaf = item.leaf(of: block) {
            if item.kind == .tool { return opened(item) ? estimateOutput(leaf, block, item: item, context: context) : 0 }
            let col = column(item, context)
            return first + estimate(leaf, block, item: item, width: (col.right - col.left) * (item.role == .user ? 0.7 : 1), context: context)
        }
        switch block.kind {
        case .toolHeader: return first + 32 + shown
        case .diffLine: return opened(item) ? estimateDiff(block, item: item, context: context) : 0
        case .toolLine, .toolMore:
            guard opened(item) else { return 0 }
            let (shell, wraps) = MacAgentPaneMarks.output(item)
            let frame = Self.outputFrame(shell: shell, wraps: wraps, boxed: false, col: column(item, context))
            let rows = wraps == false ? 1 : TextLayoutEngine.estimatedLines(bytes: Int(block.end - block.start), newlines: 0,
                                                                            columns: Int(max(20, frame.room / 7.23)))
            let foot = shell ? item.fold == nil ? 20 : 40 : 8 + outputFoot(item)
            return Double(rows) * 18 + Self.underCut(block, item, shell: shell) + (block.flags.contains(.lastInItem) ? foot : 0)
        case .codeLine: return estimateCode(block)
        case .image: return first + min(360, max(40, Double(item.imageSize.height)))
        default:
            let columns = Int(max(40, column(item, context).proseWidth / 7.4))
            let lines = TextLayoutEngine.estimatedLines(bytes: Int(block.end - block.start), newlines: 0, columns: columns)
            return first + Double(lines) * 22.75 + 12
        }
    }

    /// A row's lines draw at Verbose, or once the reader opened it.
    func opened(_ item: TranscriptItem) -> Bool { detail == .verbose || MacAgentPaneMarks.isOpen(item) }

    static let empty = LaidBlock(height: 0, glyphs: [], rects: [], lines: [], text: "", links: [],
                                         linkRanges: [], imageFrame: nil)

    var markdownStyle: MarkdownTextStyle {
        MarkdownTextStyle(body: body, bold: bodyBold, italic: Self.italic(body), boldItalic: Self.italic(bodyBold),
                          code: inlineCode, text: MacColor.text.index, secondary: MacColor.text.index,
                          link: MacColor.link.index, codeText: MacColor.text.index)
    }

    private func tableStyle(bold: Bool) -> MarkdownTextStyle {
        let base = bold ? tableBold : tableFont
        return MarkdownTextStyle(body: base, bold: tableBold, italic: Self.italic(base), boldItalic: Self.italic(tableBold),
                                 code: bold ? tableBoldCode : tableCode, text: MacColor.text.index, secondary: MacColor.text.index,
                                 link: MacColor.link.index, codeText: MacColor.text.index)
    }

    var inlineCodeStyle: InlineCodeStyle {
        InlineCodeStyle(background: MacColor.inlineCodeBackground.index, radius: 5, padX: 5, padY: 0.75)
    }

    /// One block's slice of a card (fill `--cv-codeblock-bg`, 1 px inset ring, radius 12): the ring as the outer
    /// shape and the fill inset 1 px on its sides, and on its top and bottom where the card starts and ends. `hangs`: under a
    /// chart's bar, inside that card's own ring, which shows through this one's.
    func card(_ outer: CGRect, top: Bool, bottom: Bool, hangs: Bool = false) -> [PlacedRect] {
        let corners: UInt8 = (top && !hangs ? 3 : 0) | (bottom ? 12 : 0), radius: Float = hangs ? 8 : 12
        let inner = CGRect(x: outer.minX + 1, y: outer.minY + (top ? 1 : 0), width: outer.width - 2,
                           height: outer.height - (top ? 1 : 0) - (bottom ? 1 : 0))
        let fill = [PlacedRect(rect: outer, color: (hangs ? MacColor.ringTwice : .cardRing).index, radius: corners == 0 ? 0 : radius, corners: corners),
                    PlacedRect(rect: inner, color: MacColor.card.index, radius: corners == 0 ? 0 : radius - 1, corners: corners)]
        return hangs && top ? fill + [PlacedRect(rect: CGRect(x: inner.minX, y: outer.minY, width: inner.width, height: 1), color: MacColor.cardRing.index)] : fill
    }

    /// `plain`: its links are drawn already.
    func finish(_ text: TextLayout, height: CGFloat, rects: [PlacedRect] = [], icons: [PlacedIcon] = [],
                imageFrame: CGRect? = nil, controls: [PlacedControl] = [], imageRadius: CGFloat = 8,
                imageFills: Bool = false, imageOutline: ColorIndex = TranscriptPalette.clear,
                changesAt: Double? = nil, sideways: SidewaysBox? = nil, plain: Bool = false, tips: [PlacedTip] = [],
                anchors: [PlacedAnchor] = []) -> LaidBlock {
        LaidBlock(height: height, glyphs: text.glyphs, rects: rects + text.rects + (plain ? [] : underlines(text.linkRanges, text.lines)),
                  icons: text.icons + icons,
                  lines: text.lines, text: text.string.string, links: text.links, linkRanges: text.linkRanges,
                  imageFrame: imageFrame, controls: controls, imageRadius: imageRadius, imageFills: imageFills,
                  imageOutline: imageOutline, changesAt: changesAt, sideways: sideways, tips: tips, anchors: anchors)
    }

    /// A link's underline (`.is-web`): 1 px, 3 under the baseline, at 40 % of its colour until the pointer is on the link.
    private func underlines(_ links: [(NSRange, Int)], _ lines: [LaidLine]) -> [PlacedRect] {
        var rects: [PlacedRect] = []
        for (range, link) in links {
            for piece in RichWords.pieces(of: range, in: lines) {
                var line = PlacedRect(rect: CGRect(x: piece.x, y: piece.line.origin.y + 3, width: piece.width, height: 1), color: MacColor.linkLine.index)
                line.pointed = (.link(link), false)
                rects.append(line)
                line.color = MacColor.link.index
                line.pointed = (.link(link), true)
                rects.append(line)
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
            var left = col.proseLeft, width = col.proseWidth, lineHeight = prose, strut = body
            var rects: [PlacedRect] = []
            var marker: TextLayout?
            switch block.kind {
            case .heading:
                var start = range.lowerBound
                while start < range.upperBound, bytes[start] == 32 || bytes[start] == UInt8(ascii: "#") { start += 1 }
                let (font, height) = headings[max(1, min(6, Int(block.meta))) - 1]
                InlineMarkdown.append(bytes, start..<range.upperBound, style: markdownStyle, base: font,
                                      color: MacColor.text.index, into: &builder)
                lineHeight = .page(height)
                strut = font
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
                let read = MacAgentPaneTable.read(bytes, range, regular: tableStyle(bold: false), bold: tableStyle(bold: true))
                let table = MacAgentPaneTable(font: tableFont, inlineCode: InlineCodeStyle(background: MacColor.inlineCodeBackground.index, radius: 4, padX: 3, padY: 0.5),
                                              fonts: context.fonts)
                    .layout(read.builder, cells: read.cells, header: read.header, aligns: read.aligns, left: col.proseLeft, width: col.proseWidth,
                            top: top + 6.5, key: Int32(range.lowerBound))
                return LaidBlock(height: table.bottom + 14 + gap, glyphs: table.glyphs,
                                 rects: table.rects + underlines(table.linkRanges, table.lines),
                                 lines: table.lines, text: table.text, links: table.links, linkRanges: table.linkRanges,
                                 imageFrame: nil, sideways: table.sideways)
            default:
                InlineMarkdown.append(bytes, range, style: markdownStyle, color: MacColor.text.index, into: &builder)
            }
            let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top, width: width,
                                               lineHeight: lineHeight, wrap: true, inlineCode: inlineCodeStyle, asPage: true, strut: strut)
            if block.kind == .quote {
                rects.append(PlacedRect(rect: CGRect(x: col.proseLeft, y: top, width: 3.5, height: text.bottom - top),
                                        color: MacColor.strongRule.index, radius: 2))
            }
            var laid = text
            if let marker { laid.glyphs += marker.glyphs }
            return finish(laid, height: text.bottom + gap, rects: rects)
        }
    }

    /// The timestamp line over the turn (DateLine.tsx, `.cv-date-line`): 14/20 muted, centred across the column in
    /// the gap over the bubble. Glyphs only, so copy and VoiceOver skip it as the pane's chrome.
    func dateLine(_ item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext) -> [PlacedGlyph] {
        item.title.hasPrefix(MacAgentPaneMarks.date) ? dateLine(String(item.title.dropFirst()), top: top, col: col, context: context) : []
    }

    /// `words` in the middle of the room over what starts at `top`.
    func dateLine(_ words: String, top: CGFloat, col: Column, context: BlockLayoutContext) -> [PlacedGlyph] {
        var date = DisplayBuilder()
        date.append(words, font: body, color: MacColor.muted.index)
        let width = TextLayoutEngine.layout(date, fonts: context.fonts, left: 0, top: 0, width: 600, lineHeight: .page(20),
                                            wrap: false).maxLineWidth
        return TextLayoutEngine.layout(date, fonts: context.fonts, left: ((col.left + col.right - width) / 2).rounded(),
                                       top: top / 2 - 10, width: width + 1, lineHeight: .page(20), wrap: false).glyphs
    }

    /// A finished turn's fold (the Mac mapping's `Worked for Ns` row, `.cv-worked.has-divider`): 14/20 muted at the prose
    /// edge, centred in 32 px, a chevron when it hides tool work, and a 1 px rule across the column 33 down; what follows
    /// starts 40 under the row's top. `top` below is 4 down in it.
    /// `page`: the same line as the page drew it, whose time ticks while its turn runs (``MacAgentPanePageRow``).
    func foldRow(_ item: TranscriptItem, page: MacAgentPanePageRow?, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var words = page?.words(at: context.now) ?? MacAgentPaneMarks.title(item)
        // Its words give way to "New" at its end, never to the longer ones (unread.css: `3ch` and a gap).
        if page?.news != nil, col.proseWidth > 150 {
            words = Self.oneLine(words, font: body, width: col.proseWidth - 3 * Self.lineWidth("0", body) - 8 - (page?.toggles == true ? 15 : 0))
        }
        var builder = DisplayBuilder()
        builder.append(words, font: body, color: MacColor.muted.index)
        if let word = page?.word, !word.isEmpty { builder.append("  " + word, font: body, color: MacColor.failure.index) }
        // A turn another agent's message started has no bubble: its fold keeps a turn's room under the footer above
        // (React 57 from the footer's buttons to the fold's line, against 28; verify ea00197c agentmsg-4).
        let top = top + (MacAgentPaneMarks.isUnprompted(item) && context.previous != nil ? 29 : 0)
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.proseLeft, top: top + 2,
                                           width: col.proseWidth, lineHeight: .page(20), wrap: false)
        // The fold opens when it hides work (`foldEmpty` draws no chevron and no button: TurnRows.tsx WorkedFor).
        let folds = page?.toggles ?? (item.status == .completed)
        let open = MacAgentPaneMarks.isOpen(item)
        let icons = folds
            ? [Self.chevron(after: col.proseLeft + text.maxLineWidth, mid: top + 12, open: open)]
            : []
        let news = page?.news.map { newsWords($0, middle: top + 12, col: col, context: context) } ?? []
        // The page's row: 32 around its line, as far as the column goes, or to the words over what is new.
        let line = CGRect(x: col.proseLeft, y: top - 4, width: (news.first.map { CGFloat($0.x) - 8 } ?? col.right) - col.proseLeft, height: 32)
        let controls = folds ? [openingLine(line, label: words)] : []
        // A failed turn's fold has no rule under it while its error card follows it (measured off the pane), only
        // opened over its work; nor has a closed fold of a turn with no reply (`data-alone`: the rule shows once it opens).
        let failed = page == nil && words.hasPrefix("Failed after ")
        let ruled = failed ? folds && open : open || !(page?.alone ?? MacAgentPaneMarks.isAlone(item))
        let rules = !ruled ? [] : [
            PlacedRect(rect: CGRect(x: col.proseLeft, y: top + 29, width: col.right - col.proseLeft, height: 1),
                       color: (page?.news == nil ? MacColor.rule : .unread).index),
        ]
        // 16 of the 40 are the gap a reply has over it; the work an opened one shows has none.
        let height = top + 20 + (folds && open ? 16 : 0)
        return finish(text, height: height, rects: rules, icons: icons, controls: controls, changesAt: page?.nextTick(after: context.now))
            .with(height: height, glyphs: news, reach: folds ? [line] : [])
    }

    /// An opened edit's line (EditDiff.tsx, diffTheme.ts): 12/18 Menlo, a tinted row and a side bar for added and
    /// removed lines (no +/- characters), a 24 px muted separator for a hunk; file headers are the card's header.
    private func diffLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        guard let line = block.patch, line.kind == .code || line.kind == .hunk && line.number > 0 else { return Self.empty }
        let last = block.flags.contains(.lastInItem), hunk = line.kind == .hunk
        return item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            let mark = range.isEmpty || hunk ? UInt8(ascii: " ") : bytes[range.lowerBound]
            var builder = DisplayBuilder()
            if hunk {
                builder.append("\(line.number) unmodified line\(line.number > 1 ? "s" : "")", font: Self.system(12, bold: false), color: MacColor.muted.index)
            } else {
                // The +, - or space mark is drawn as the tint and bar, over them the code in its file's colours.
                appendSyntax(bytes, range.isEmpty ? range : (range.lowerBound + 1)..<range.upperBound,
                             language: Self.language(path: Self.rowLabel(item).0), ink: context.ink, plain: .text, into: &builder)
            }
            builder.setTabs(every: Self.hanging(code))
            let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 12, top: 0,
                                               width: col.right - col.left - 24, lineHeight: .page(hunk ? 24 : 18), wrap: false)
            let height = text.bottom
            let box = diffBox(text, left: col.left + 12 - codeAdvance, right: col.right - 1, last: last, scrolls: !hunk)
            var rects = card(CGRect(x: col.left, y: 0, width: col.right - col.left, height: height + (last ? 8 : 0)),
                             top: false, bottom: last)
            if mark == UInt8(ascii: "+") || mark == UInt8(ascii: "-") {
                let added = mark == UInt8(ascii: "+")
                rects.append(PlacedRect(rect: CGRect(x: col.left + 1, y: 0, width: col.right - col.left - 2, height: height),
                                        color: (added ? MacColor.diffAddLine : .diffDeleteLine).index))
                rects[rects.count - 1].fades = true
                rects.append(PlacedRect(rect: CGRect(x: col.left + 1, y: 0, width: 2, height: height),
                                        color: (added ? MacColor.diffAddText : .diffDeleteText).index))
            }
            return finish(text, height: height + (last ? 16 : 0), rects: rects, sideways: box)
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

    static func system(_ size: CGFloat, bold: Bool) -> CTFont {
        #if os(macOS)
        return NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #else
        return UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #endif
    }

    static func tabular(_ size: CGFloat, bold: Bool) -> CTFont {
        #if os(macOS)
        return NSFont.monospacedDigitSystemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #else
        return UIFont.monospacedDigitSystemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #endif
    }

    /// The pane's code face (`--cv-mono`): the first of `families` there is, which is the terminal's own. The host sends "Menlo" when
    /// that names none (appearance.ts `codeFontFamily`), and so does a page that told nothing: Menlo's advances set where lines wrap
    /// (verifier on 558bb23: SF Mono drew 61 characters 450 px wide where React drew 439).
    static func mono(_ size: CGFloat, bold: Bool = false, in families: [String] = []) -> CTFont {
        for family in families + ["Menlo"] {
            if family == "ui-monospace" { break }
            if family == "Menlo" {
                let menlo = CTFontCreateWithName((bold ? "Menlo-Bold" : "Menlo-Regular") as CFString, size, nil)
                if (CTFontCopyFamilyName(menlo) as String) == family { return menlo }
                continue
            }
            let weight = bold ? 0.3 : 0.0
            let traits = [kCTFontWeightTrait: weight] as CFDictionary
            let wanted = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family, kCTFontTraitsAttribute: traits] as [CFString: Any] as CFDictionary)
            let font = CTFontCreateWithFontDescriptor(wanted, size, nil)
            if (CTFontCopyFamilyName(font) as String).lowercased() == family.lowercased() { return font }
        }
        return systemMono(size, bold: bold)
    }

    /// `ui-monospace`.
    static func systemMono(_ size: CGFloat, bold: Bool = false) -> CTFont {
        #if os(macOS)
        return NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #else
        return UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
        #endif
    }

    static func italic(_ font: CTFont) -> CTFont {
        CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitItalic, .traitItalic) ?? font
    }
}
