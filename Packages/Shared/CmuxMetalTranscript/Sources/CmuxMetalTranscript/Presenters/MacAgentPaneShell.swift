import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// An opened shell call's Shell card (ShellBlock.tsx, conversation.css `.cv-shell`), measured off the React pane at 1x
/// (verify 215a408f tool-open-3): the card 8 under its row, padded 12, its 1 px ring and fill a code card's; the
/// "Shell" label 13/20 muted, the folder and the time beside it, with Copy at its end; the command 12/18 mono 39 under
/// the card's top, its `$` muted, its program blue and flags purple (ShellCommand); a 1 px rule 9 under the command;
/// the output 8 under the rule, 12/18 muted, 12 above the card's bottom. The row's header block draws the card down to
/// the output; each output line is one slice of it (``shellOutputLine``). Wrap lines (`WrapButton kind="output"`) sits
/// left of Copy, or in its place under a command that printed nothing, drawn only while the pointer is over the card
/// (`.cv-shell:hover .cv-shell__wrap`). Unwrapped, lines longer than the card scroll sideways in it, fading out over the
/// last 32 px (`.cv-shell__body[data-more-right]`'s mask).
///
/// Any other call's output (ToolOutputBody.tsx, `.cv-tool-output`) is a card of its own 4 under its row, its lines 8 and 12
/// in (``outputTop(_:page:rowBottom:col:)``); where it has a Wrap lines button, its text ends short of it. One that is Markdown
/// reads there as a reply does (``outputLeaf(_:_:item:col:context:)``), and a button under the card shows it as it came.
extension MacAgentPanePresenter {
    /// The card's top part under a row ending at `rowBottom`: the header block's height and its drawing.
    /// `page`: the card's words the page drew (its folder, time and exit code).
    func shellCard(_ item: TranscriptItem, command: String, page: MacAgentPanePageRow?, rowBottom: CGFloat, hasOutput: Bool, col: Column,
                   context: BlockLayoutContext)
        -> (height: CGFloat, glyphs: [PlacedGlyph], rects: [PlacedRect], icons: [PlacedIcon], controls: [PlacedControl]) {
        let cardTop = rowBottom + 4, left = col.left + 12, width = col.right - col.left - 24
        var header = DisplayBuilder()
        header.append("Shell", font: row, color: MacColor.muted.index)
        let title = TextLayoutEngine.layout(header, fonts: context.fonts, left: left, top: cardTop + 12, width: width,
                                            lineHeight: .page(20), wrap: false)
        // 8 apart on the label's line, centred: the folder the command ran in, cut where it would run into Wrap lines, and
        // how long it took (`.cv-shell__folder`, `.cv-shell__time`).
        var beside: [PlacedGlyph] = [], x = left + title.maxLineWidth + 8
        let took = page?.took ?? "", digits = Self.tabular(12, bold: false)
        // Records name no button where there is nothing to wrap; the page's Shell card always has it.
        let wraps = hasOutput || page != nil ? MacAgentPaneMarks.output(item).wraps : nil
        let buttons = (hasOutput ? 1 : 0) + (wraps == nil ? 0 : 1)
        let room = col.right - (buttons == 0 ? 12 : 20 + 26 * CGFloat(buttons)) - x - (took.isEmpty ? 0 : 8 + Self.lineWidth(took, digits))
        let folder = Self.oneLine(page?.folder ?? "", font: code, width: max(0, room))
        for (words, font) in [(folder, code), (took, digits)] where !words.isEmpty {
            var part = DisplayBuilder()
            part.append(words, font: font, color: MacColor.muted.index)
            let placed = TextLayoutEngine.layout(part, fonts: context.fonts, left: x, top: cardTop + 13, width: col.right - x,
                                                 lineHeight: .page(18), wrap: false)
            beside += placed.glyphs
            x += placed.maxLineWidth + 8
        }
        var line = DisplayBuilder()
        line.append("$ ", font: code, color: MacColor.muted.index)
        for (words, color) in Self.shellInk(command, item.ink) { line.append(words, font: code, color: color.index) }
        let commandLine = TextLayoutEngine.layout(line, fonts: context.fonts, left: left, top: cardTop + 39, width: width,
                                                  lineHeight: .page(18), wrap: true, hanging: Self.hanging(code))
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        // Copy takes the output (`CopyButton text={raw.text}`), drawn only when there is some.
        let end = CGPoint(x: col.right - 19, y: cardTop + 22)
        if hasOutput {
            let copy = CGRect(x: end.x - 8, y: end.y - 8, width: 16, height: 16)
            icons.append(PlacedIcon(rect: copy, name: MacAgentPaneMarks.icon("action.copy"), color: MacColor.codeActions.index))
            controls.append(iconButton(copy.insetBy(dx: -5, dy: -5), action: "copy-shell", label: "Copy"))
        }
        if let wraps {
            let button = wrapButton(at: CGPoint(x: end.x - (hasOutput ? 26 : 0), y: end.y), wraps: wraps)
            icons.append(button.icon)
            controls.append(button.control)
        }
        let ruleY = commandLine.bottom + 9
        // "Exit code 1" in the failure red, 8 under the rule, the output 8 under it (`.cv-shell__exit`).
        var exit = TextLayout?.none
        if let words = page?.exit, !words.isEmpty {
            var said = DisplayBuilder()
            said.append(words, font: row, color: MacColor.failure.index)
            exit = TextLayoutEngine.layout(said, fonts: context.fonts, left: left, top: ruleY + 8, width: width,
                                           lineHeight: .page(20), wrap: false)
        }
        let foot = exit?.bottom ?? (hasOutput ? ruleY : commandLine.bottom)
        let bottom = foot + (hasOutput ? 8 : 12)
        var rects = card(CGRect(x: col.left, y: cardTop, width: col.right - col.left, height: bottom - cardTop),
                         top: true, bottom: !hasOutput)
        if hasOutput || exit != nil {
            rects.append(PlacedRect(rect: CGRect(x: left, y: ruleY, width: width, height: 1), color: MacColor.cardRing.index))
        }
        return (hasOutput ? bottom : bottom + 8, title.glyphs + beside + commandLine.glyphs + (exit?.glyphs ?? []), rects, icons,
                controls)
    }

    /// Wrap lines over a block whose card is under the pointer, around its middle: pressed (the lines wrap), at full ink.
    func wrapButton(at middle: CGPoint, wraps: Bool) -> (icon: PlacedIcon, control: PlacedControl) {
        let glyph = CGRect(x: middle.x - 8, y: middle.y - 8, width: 16, height: 16)
        return (PlacedIcon(rect: glyph, name: MacAgentPaneMarks.icon("text.wrap"), color: (wraps ? MacColor.text : .codeActions).index,
                           revealsOnHover: true),
                iconButton(glyph.insetBy(dx: -5, dy: -5), action: "wrap", label: "Wrap lines"))
    }

    /// The top of the card a call's output that is not a shell's stands in, under a row ending at `rowBottom`: down to its first
    /// line, its corner Wrap lines over the lines that scroll under it (`.cv-tool-output__actions`).
    func outputTop(_ item: TranscriptItem, rowBottom: CGFloat, col: Column) -> (height: CGFloat, rects: [PlacedRect], button: (icon: PlacedIcon, control: PlacedControl)?) {
        let top = rowBottom + 4
        // Deep enough for its round corners: the lines' own slices go on over it.
        let rects = card(CGRect(x: col.left, y: top, width: col.right - col.left, height: 24), top: true, bottom: false)
        return (top + 8, rects, MacAgentPaneMarks.output(item).wraps.map { wrapButton(at: CGPoint(x: col.right - 51, y: top + 17), wraps: $0) })
    }

    public func keepsLane(_ item: TranscriptItem) -> Bool {
        item.kind == .tool && opened(item) && MacAgentPaneMarks.output(item).wraps == false
    }

    /// The box an output's lines scroll in, `pad` in from its sides.
    struct OutputFrame {
        var left: CGFloat, right: CGFloat, pad: CGFloat
        var room: CGFloat { right - left - 2 * pad }
    }

    /// A Shell card's lines run between its paddings; any other output's to its card's edges, short of its corner button's
    /// column (32 of padding, then 26 of button and 6 beside it). One taller than its box (`boxed`) keeps 8 more at its right
    /// for the scrollbar, which takes them whether it shows or not (scrollers.ts `::-webkit-scrollbar`).
    static func outputFrame(shell: Bool, wraps: Bool?, boxed: Bool, col: Column) -> OutputFrame {
        let bar: CGFloat = boxed ? 8 : 0
        if shell { return OutputFrame(left: col.left + 12, right: col.right - 12 - bar, pad: 0) }
        return OutputFrame(left: col.left, right: col.right - (wraps == nil ? 0 : 64) - bar, pad: 12)
    }

    /// One line of an output, 12/18 mono muted: `.cv-line`, hanging 2ch under itself where it wraps.
    private func outputText(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, frame: OutputFrame, wraps: Bool, context: BlockLayoutContext) -> TextLayout {
        var builder = DisplayBuilder()
        builder.append(bytes: bytes, range, font: code, color: MacColor.muted.index)
        if range.isEmpty { builder.append(" ", font: code, color: MacColor.muted.index) }
        builder.setTabs(every: 4 * Self.hanging(code))
        return TextLayoutEngine.layout(builder, fonts: context.fonts, left: frame.left + frame.pad, top: 0, width: frame.room,
                                       lineHeight: .page(18), wrap: wraps, hanging: wraps ? Self.hanging(code) : 0)
    }

    /// One line of an opened call's output, a slice of its card. The last closes the card, 12 under it (a shell's) or 8, and
    /// keeps 8 below as a row's own room. Unwrapped, the lines scroll sideways together, their right edge fading while more
    /// lies past it, over an 8 px lane for the thumb: a shell's own (``shellLane(live:runWidth:room:)``), or the other card's
    /// bottom padding.
    func outputLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        if let leaf = item.leaf(of: block) { return outputLeaf(block, leaf, item: item, col: col, context: context) }
        let (shell, button) = MacAgentPaneMarks.output(item), wraps = button ?? true, last = block.flags.contains(.lastInItem)
        let frame = Self.outputFrame(shell: shell, wraps: button, boxed: context.boxed, col: col)
        let text = block.kind == .toolMore
            ? Array("\(block.extra) more lines".utf8).withUnsafeBufferPointer { outputText($0, 0..<$0.count, frame: frame, wraps: wraps, context: context) }
            : item.text.withUnsafeBufferPointer {
                outputText($0, Int(block.start)..<min(Int(block.end), $0.count), frame: frame, wraps: wraps, context: context)
            }
        var box: SidewaysBox?, foot: CGFloat = last ? shell ? 12 : 8 : 0
        if !wraps {
            var thumb = SidewaysBox.Thumb.page
            thumb.color = MacColor.outputThumb.index
            let lane = !last ? 0 : shell ? Self.shellLane(live: item.status == .running, runWidth: max(context.runWidth, text.maxLineWidth), room: frame.room) : 8
            box = SidewaysBox(rect: CGRect(x: frame.left, y: 0, width: frame.right - frame.left, height: text.bottom + lane),
                              content: text.maxLineWidth + 2 * frame.pad, key: 0, edges: .fadeRight(32), thumb: lane > 0 ? thumb : nil,
                              shared: 0..<text.glyphs.count)
            box?.pad = 2 * frame.pad
            foot = shell ? foot + lane : lane
        }
        foot += Self.underCut(block, item, shell: shell)
        return outputSlice(finish(text, height: text.bottom + foot, sideways: box), item: item, last: last, shell: shell, col: col, context: context)
    }

    /// The room between the "…" over a long output's end and its lines: a shell's box parts its pieces by 8 (`.cv-shell__body`
    /// `gap`), any other's "…" is a line of its text.
    static func underCut(_ block: Block, _ item: TranscriptItem, shell: Bool) -> CGFloat {
        guard shell, block.start == 0, let fold = item.fold, fold.cut, !fold.open, item.leaves == nil else { return 0 }
        return 8
    }

    /// One leaf of an output that is Markdown, in its card (ToolOutputBody.tsx, `.cv-tool-output__markdown`): read as a reply is, at a
    /// reply's size, 8 and 12 in, its corner's room kept though it has no button there. All of it fades at the box's foot.
    private func outputLeaf(_ block: Block, _ leaf: RichLeaf, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let last = block.flags.contains(.lastInItem)
        let words = rich(block, leaf, item: item, top: 0, col: Self.markdownColumn(col, boxed: context.boxed), context: context)
        return outputSlice((context.boxed ? words.fading() : words).with(height: words.height + (last ? 8 : 0)), item: item, last: last, shell: false, col: col, context: context)
    }

    /// Between the paddings of an output's card: short of its corner's 32, and the 6 beside a button that is not there.
    private static func markdownColumn(_ col: Column, boxed: Bool) -> Column { Column(left: col.left + 12, right: col.right - 38 - 12 - (boxed ? 8 : 0)) }

    /// `laid` on its slice of an output's card. The last closes the card, over it Show all of an output of which only the end is here,
    /// the card's whole bottom row (`.cv-output-more`), and 4 under it the button that shows Markdown as it came.
    private func outputSlice(_ laid: LaidBlock, item: TranscriptItem, last: Bool, shell: Bool, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var outer = CGRect(x: col.left, y: 0, width: col.right - col.left, height: laid.height)
        guard last else { return laid.with(height: laid.height, under: card(outer, top: false, bottom: false)) }
        var foot = DrawnPieces()
        if let fold = item.fold {
            let row = CGRect(x: col.left, y: outer.maxY - (shell ? 12 : 0), width: outer.width, height: Self.outputMore)
            foot = moreRow(fold, action: "unfold", in: row, left: col.left + 12, line: 16, over: 8, context: context)
            outer.size.height = row.maxY
        }
        foot.rects = card(outer, top: false, bottom: true)
        let page = MacAgentPanePageRow(item)
        if let page, !page.source.isEmpty {
            let button = quietButton(page.source, gap: 4, open: page.asCame, action: "source", at: CGPoint(x: col.left, y: outer.maxY + 4), context: context)
            foot.glyphs += button.glyphs
            foot.icons += button.icons
            foot.controls += button.controls
        }
        return laid.with(height: outer.maxY + Self.outputRoom(page)).with(foot)
    }

    /// The row at the foot of a long output's card, which takes a Shell card's 12 of padding; and what the button under one's card takes.
    private static let outputMore: CGFloat = 32, outputSource: CGFloat = 20

    /// The room under an output's card, with its button there.
    private static func outputRoom(_ page: MacAgentPanePageRow?) -> CGFloat {
        let source = page?.source.isEmpty == false ? outputSource : 0
        return source + (page?.kind == .result ? resultRoom : 8)
    }

    /// What stands under the last line of an output that is not a shell's, past its card's own padding.
    func outputFoot(_ item: TranscriptItem) -> Double {
        Double(Self.outputRoom(MacAgentPanePageRow(item)) + (item.fold == nil ? 0 : Self.outputMore))
    }

    func estimateOutput(_ leaf: RichLeaf, _ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double {
        let col = Self.markdownColumn(column(item, context), boxed: false)
        return (block.flags.contains(.lastInItem) ? 8 + outputFoot(item) : 0) + estimate(leaf, block, item: item, width: col.right - col.left, context: context)
    }

    /// The room under a shell's unwrapped output for the thumb: while a line runs past the box, and all the while its command
    /// runs, so a line that starts or stops running past moves nothing (`.cv-shell__body[data-live]`).
    static func shellLane(live: Bool, runWidth: CGFloat, room: CGFloat) -> CGFloat {
        live || runWidth > room + 0.5 ? SidewaysBox.Thumb.page.lane : 0
    }

    public func overflowsBox(_ item: TranscriptItem, lines: Int, context: BlockLayoutContext) -> Bool {
        if item.role == .user { return promptOverflows(item, context: context) }
        if MacAgentPaneMarks.isDetails(item) { return opened(item) && plainOverflows(item, in: Self.detailsCard(column(item, context)), lines: lines, context: context) }
        guard item.kind == .tool, opened(item), !MacAgentPaneMarks.isCard(item), !MacAgentPaneMarks.isHidden(item),
              MacAgentPanePageRow(item)?.thought != true else { return false }
        if let page = MacAgentPanePageRow(item), page.kind == .field { return fieldOverflows(item, page, lines: lines, context: context) }
        if let part = MacAgentPanePageRow(item)?.part, part != .output {
            return Self.partCard(part, column(item, context)).map { plainOverflows(item, in: $0, lines: lines, context: context) } ?? false
        }
        if let leaves = item.leaves {
            let most: CGFloat = 8 * 18 + 0.5
            return richHeight(item, leaves, col: Self.markdownColumn(column(item, context), boxed: false), most: most, context: context) > most
        }
        guard lines <= 8 else { return true }
        let (shell, button) = MacAgentPaneMarks.output(item)
        guard button != false else { return false }
        let frame = Self.outputFrame(shell: shell, wraps: button, boxed: false, col: column(item, context))
        // Most lines fit, or run on so long that no layout is needed to tell.
        return item.text.withUnsafeBufferPointer { bytes in
            let ranges = bytes.split(separator: UInt8(ascii: "\n"), maxSplits: 8, omittingEmptySubsequences: false).prefix(lines).map(\.indices)
            let widths = ranges.map { codeWidth(UnsafeBufferPointer(rebasing: bytes[$0]), tab: 8) }
            guard widths.contains(where: { $0 > frame.room }) else { return false }
            if widths.reduce(0, { $0 + max(1, ($1 / frame.room).rounded(.down)) }) > 8 { return true }
            return ranges.reduce(0) { $0 + outputText(bytes, $1, frame: frame, wraps: true, context: context).lines.count } > 8
        }
    }

    /// The box a call's output or an edit's lines scroll in once they are more than eight rows tall (blockPartsModel.ts
    /// `PREVIEW_LINES`; an edit counts its lines, not its rows), its foot fading out while more lies under it. A Shell
    /// card's keeps a swipe at its end to itself and stays at its newest line while its command runs. An `Edited` card
    /// shows its files' lines whole.
    public func lineBox(_ item: TranscriptItem, context: BlockLayoutContext) -> ScrollBoxRule? {
        if item.role == .user { return promptBox(item, context: context) }
        if MacAgentPaneMarks.isDetails(item) { return opened(item) ? plainBox(Self.detailsCard(column(item, context))) : nil }
        guard opened(item), !MacAgentPaneMarks.isCard(item), !MacAgentPaneMarks.isHidden(item) else { return nil }
        let col = column(item, context)
        var rule = ScrollBoxRule(height: 8 * 18)
        rule.left = Double(col.left)
        rule.right = Double(col.right)
        rule.fadeBottom = 28
        // Under the last line: its lane or padding, what the card keeps below that, and the row's own room.
        if item.kind == .diff {
            let file = MacAgentPaneMarks.isFile(item), frame = Self.diffFrame(item, col: col)
            if file ? frame.shared || Self.editFlags(item).contains("f") : detail == .normal && MacAgentPaneMarks.isEdit(item) { return nil }
            guard Self.isLongDiff(item.text) else { return nil }
            if Self.editFlags(item).contains("r") { rule.height = Double(8 * Peek.line + Peek.over) }
            rule.left = Double(file ? frame.left : col.left)
            rule.under = Double(file ? Self.diffLane(Self.editFlags(item)) : SidewaysBox.Thumb.code.lane)
            rule.foot = file ? rule.under + Double(frame.below) : 16
            return rule
        }
        let page = MacAgentPanePageRow(item)
        guard page?.thought != true else { return nil }
        if let page, page.kind == .found { return foundBox(item, page, context: context) }
        if let page, page.kind == .field { return fieldRule(page, col: col) }
        if let part = page?.part, part != .output { return Self.partCard(part, col).map(plainBox) }
        let (shell, button) = MacAgentPaneMarks.output(item), frame = Self.outputFrame(shell: shell, wraps: button, boxed: false, col: col)
        if item.leaves != nil {
            // Its foot's padding goes by with its words, and fades with them.
            rule.height += 8
            rule.over = 8
            rule.foot = outputFoot(item)
            rule.bar = ScrollBoxRule.Bar(width: 4, right: 38 + 2, ends: 2, least: 4, timing: .page, color: MacColor.outputThumb.index)
            rule.bar?.over = 8
            return rule
        }
        // Its thumb: 4 px with 2 clear on each side, at the right of the box.
        var bar = ScrollBoxRule.Bar(width: 4, right: Double(col.right - frame.right) + 2, ends: 2, least: 4, timing: .page, color: MacColor.outputThumb.index)
        if shell {
            let live = item.status == .running
            rule.under = button == false ? Double(Self.shellLane(live: live, runWidth: context.runWidth, room: frame.room - 8)) : 0
            rule.foot = rule.under + (item.fold == nil ? 20 : Double(Self.outputMore) + 8)
            rule.contains = true
            rule.follows = live
        } else {
            rule.over = 8
            rule.under = 8
            rule.foot = 8 + outputFoot(item)
            // It runs down the card's paddings too, but for the one the sideways thumb takes.
            bar.over = 8
            bar.under = button == false && context.runWidth > frame.room - 8 + 0.5 ? 0 : 8
        }
        rule.bar = bar
        return rule
    }

    /// The box an opened run of calls scrolls in once it is over 224 px tall (conversation.css `.cv-run-scroll`): faded 24 px
    /// at each edge with more past it, and at its newest line while one of its calls runs. An edited-files card's files are
    /// one stack, 60% of the page tall at most (EditedFilesCard.css `.acpmux-edited-stack`): each file's name stays at its top
    /// while its lines go clear under it.
    public func runs(_ item: TranscriptItem) -> [String] { MacAgentPaneMarks.runs(item) }

    public func runBox(after opening: TranscriptItem?, context: BlockLayoutContext) -> ScrollBoxRule {
        let col = column(context.width)
        var rule = ScrollBoxRule(height: 224)
        rule.left = Double(col.left)
        rule.right = Double(col.right)
        rule.bar = ScrollBoxRule.Bar(width: 7, right: 3, ends: 3, least: 26, timing: .overlay, color: MacColor.overlayThumb.index)
        if let opening, MacAgentPaneMarks.isEdit(opening) {
            rule.height = context.pageHeight > 0 ? 0.6 * Double(context.pageHeight) : .infinity
            rule.pins = 12
            rule.card = .init(left: rule.left, right: rule.right, radius: 10, ring: MacColor.editCardEdge.index,
                              head: Double(Self.editHead(col.right - col.left)))
            return rule
        }
        rule.fadeTop = 24
        rule.fadeBottom = 24
        rule.fadesAll = true
        rule.follows = opening.flatMap(MacAgentPanePageRow.init)?.follows == true
        return rule
    }

    /// Whether an edit has more than eight lines, its headers and the hunks' own lines aside.
    static func isLongDiff(_ patch: [UInt8]) -> Bool {
        var lines = 0
        patch.withUnsafeBufferPointer { bytes in
            PatchLine.read(bytes) { _, line in
                if line.kind == .code { lines += 1 }
                return lines <= 8
            }
        }
        return lines > 8
    }

    /// Whether a call's output wraps before the reader flips it (blockWrap.ts `outputWraps`): everything but a
    /// table, which is at least two of its first 200 printed rows with a column gap (two spaces or a tab between
    /// printed characters, or box drawing), and at least half of them.
    public static func outputWraps(_ text: [UInt8]) -> Bool {
        var rows = 0, gapped = 0, end = 0, lines = 0
        while end < text.count, lines < 200 {
            if text[end] == UInt8(ascii: "\n") { lines += 1 }
            end += 1
        }
        for line in String(decoding: text[..<end], as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.contains(where: { !$0.isWhitespace }) else { continue }
            rows += 1
            if hasColumnGap(line) { gapped += 1 }
        }
        return !(gapped >= 2 && gapped * 2 >= rows)
    }

    private static func hasColumnGap(_ line: Substring) -> Bool {
        var printed = false, spaces = 0, tabs = 0
        for scalar in line.unicodeScalars {
            if (0x2500...0x257F).contains(scalar.value) { return true }
            if scalar == " " { spaces += 1; continue }
            if scalar == "\t" { tabs += 1; continue }
            if printed, spaces >= 2 || tabs > 0 { return true }
            printed = !CharacterSet.whitespaces.contains(scalar)
            spaces = 0
            tabs = 0
        }
        return false
    }

    /// A wrapped command or output line's hang (`.cv-line`: `padding-inline-start: 2ch; text-indent: -2ch`): two of
    /// the mono font's `0` advances.
    static func hanging(_ font: CTFont) -> CGFloat {
        var character: UniChar = 0x30, glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1) else { return 0 }
        return 2 * CGFloat(CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1))
    }

    /// The command's words in the colours the page gave them; read here when it gave none (the records path).
    static func shellInk(_ command: String, _ ink: CodeInk?) -> [(String, MacColor)] {
        guard let ink else { return shellWords(command).map { ($0, $1.map(MacAgentPanePalette.syntax) ?? .text) } }
        let bytes = Array(command.utf8)
        var out: [(String, MacColor)] = [], at = 0
        for run in ink.line(at: 0) where at < bytes.count {
            let end = min(at + Int(run.length), bytes.count)
            out.append((String(decoding: bytes[at..<end], as: UTF8.self), MacAgentPanePalette.ink(run.color) ?? .text))
            at = end
        }
        if at < bytes.count { out.append((String(decoding: bytes[at...], as: UTF8.self), .text)) }
        return out
    }

    /// The command's words by role, near enough as ShellCommand colours them: each command's program (first word, and the first
    /// after `|`, `&&`, `||` or `;`) a function, a flag an attribute (shellHighlight.ts: ANSI slot 3, the constants'
    /// yellow), an operator a keyword, a quoted word a string, the rest plain.
    static func shellWords(_ command: String) -> [(String, MacAgentPaneSyntax.Role?)] {
        var out: [(String, MacAgentPaneSyntax.Role?)] = []
        var program = true
        var index = command.startIndex
        while index < command.endIndex {
            let c = command[index]
            if c == " " || c == "\t" {
                let end = command[index...].firstIndex { $0 != " " && $0 != "\t" } ?? command.endIndex
                out.append((String(command[index..<end]), nil))
                index = end
                continue
            }
            if c == "\"" || c == "'" {
                var end = command.index(after: index)
                while end < command.endIndex, command[end] != c { end = command.index(after: end) }
                end = end < command.endIndex ? command.index(after: end) : end
                out.append((String(command[index..<end]), .string))
                index = end
                program = false
                continue
            }
            let end = command[index...].firstIndex { $0 == " " || $0 == "\t" } ?? command.endIndex
            let word = String(command[index..<end])
            if ["|", "&&", "||", ";"].contains(word) {
                out.append((word, .keyword))
                program = true
            } else if program, word.contains("="), !word.hasPrefix("=") {
                out.append((word, nil))
            } else if program {
                out.append((word, .function))
                program = false
            } else {
                out.append((word, word.hasPrefix("-") ? .constant : nil))
            }
            index = end
        }
        return out
    }
}
