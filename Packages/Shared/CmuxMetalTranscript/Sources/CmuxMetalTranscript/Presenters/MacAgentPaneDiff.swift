import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// An edit's file as the pane draws it (EditDiff.tsx, conversation.css `.cv-edit-diff`): a 32 px row of its name, its counts
/// and its buttons over a 1 px rule, then its lines (``PatchLine``) at 12/18 mono in the file's own colours, an added line on
/// a green tint with a 4 px bar at its edge, a removed one on a red tint with a dashed bar. It stands in one of two cards
/// (``DiffFrame``): the edited-files card under a reply, whole, its name folding it (its row measured off the React pane at
/// 1x, verify 9fd0e4ac diff-open-dark), or one of its own under an opened call's line, in an eight-row box when it is long
/// (``lineBox(_:context:)``).
///
/// The card's title carries what its blocks cannot see (a block is laid out with only its own line), unit-separated:
/// the words of its row, `+N`, `-M`, the flags (`f`: the reader folded the file to its row; `w`: its lines wrap; `c`: it
/// goes on in the card of the row above it; `j`: another file follows it there; `l`: another is over it there, and a line between them; `s`: it never folds; `i`: it is one of a
/// group's; `n`: it has no Wrap lines; `r`: it is no edit but the lines a read found, its `+N` which they are; `o`: its name opens it), its line numbers (``numbers(_:)``), its path, the words on the card's Undo, and those for an edit that changes
/// no line.
extension MacAgentPanePresenter {
    private static func editField(_ item: TranscriptItem, _ index: Int) -> String? {
        let parts = MacAgentPaneMarks.title(item).split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false)
        return parts.count > index ? String(parts[index]) : nil
    }

    public static func editFlags(_ item: TranscriptItem) -> String { editField(item, 3) ?? "" }

    /// The words on an edit card's Undo, when its host names them (``MacAgentPaneMarks/edit``).
    static func editUndo(_ item: TranscriptItem) -> String? { editField(item, 6) }

    /// The card's file: its title's path, else (a whole item) its patch's `---` line.
    public static func editPath(_ item: TranscriptItem) -> String { editField(item, 5) ?? diffPath(item.text) }

    /// What a read found is in the edit's card with room of its own (FileResultCard.css `.cv-filepeek`): lines 20 tall, 8 over the
    /// first, their numbers 12 in and 8 before the code.
    enum Peek { static let line: CGFloat = 20, over: CGFloat = 8, numbers: CGFloat = 12, after: CGFloat = 8, icon: CGFloat = 20 }

    /// The file row and its rules under an opened card's `head` px head at `top`; `height` is where the lines start.
    func editFileRow(_ item: TranscriptItem, top: CGFloat, head: CGFloat, col: Column, context: BlockLayoutContext)
        -> (height: CGFloat, glyphs: [PlacedGlyph], rects: [PlacedRect], icons: [PlacedIcon], controls: [PlacedControl], tips: [PlacedTip]) {
        let flags = Self.editFlags(item), folded = flags.contains("f"), frame = Self.diffFrame(item, col: col)
        let parts = MacAgentPaneMarks.title(item).split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false)
        func band(_ y: CGFloat, _ height: CGFloat, _ color: MacColor) -> PlacedRect {
            PlacedRect(rect: CGRect(x: frame.left, y: top + head + y, width: frame.right - frame.left, height: height), color: color.index)
        }
        var rects = [band(-1, flags.contains("l") ? 0 : 1, .cardRing)]
        // In the edited-files card the row covers the card's ring.
        if frame.shared, !folded || flags.contains("j") { rects.append(band(0, 32, .editCard)) }
        if flags.contains("l") { rects.append(band(0, 1, .cardRing)) }
        if !folded { rects.append(band(31, 1, .cardRing)) }
        // A row of its own reads the page's words for the file; an edited-files card of one file, its path.
        let path = Self.editPath(item), name = MacAgentPaneMarks.isFile(item) ? parts.first.map(String.init) ?? path : path
        func laid(_ string: String, _ color: MacColor) -> TextLayout {
            var builder = DisplayBuilder()
            builder.append(string, font: row, color: color.index)
            return TextLayoutEngine.layout(builder, fonts: context.fonts, left: 0, top: top + head + 6, width: 100_000,
                                           lineHeight: .page(20), wrap: false)
        }
        // A file under its own line (`s`) never folds and opens nowhere: no chevron, no Open in Changes.
        let plain = flags.contains("s"), wraps = !flags.contains("n"), read = flags.contains("r"), icon = read ? Peek.icon : 0
        var added = laid(parts.count > 1 ? String(parts[1]) : "", read ? .muted : .diffAddCount)
        var removed = laid(parts.count > 2 ? String(parts[2]) : "", .diffDeleteCount)
        let long = laid(name, .codeText).maxLineWidth
        let fit = Self.fileRowFit(name: long,
                                  counts: icon + added.maxLineWidth + 8 + removed.maxLineWidth, width: frame.right - frame.left, plain: plain, wraps: wraps)
        let nameLeft = frame.left + (plain ? 12 : 28) + icon
        let text = ellipsized(name, font: row, color: MacColor.codeText.index, left: nameLeft, top: top + head + 6,
                              width: fit.name, context: context)
        added.offset(dx: nameLeft + fit.name + 8, dy: 0)
        removed.offset(dx: nameLeft + fit.name + 8 + added.maxLineWidth + 8, dy: 0)
        let mid = top + head + 16
        var icons = plain ? [] : [
            PlacedIcon(rect: CGRect(x: frame.left + 12, y: mid - 6, width: 12, height: 12),
                       name: MacPackIcon("disclosure.expanded", turned: folded ? -90 : 0).atlasName,
                       color: MacColor.muted.index),
        ]
        var controls = plain ? [] : [
            PlacedControl(rect: CGRect(x: frame.left + 8, y: top + head + 2, width: text.maxLineWidth + 24, height: 28),
                          action: "toggle-file", label: Self.counted([name] + parts.dropFirst().map(String.init)), radius: 6),
        ]
        // `cornerAction()` buttons, 26 px around each glyph: Wrap lines (on: the glyph at full ink), Copy diff, Open in
        // Changes (`link.external` at 14).
        let last = frame.right - (plain ? 6 : 32)
        let buttons: [(x: CGFloat, size: CGFloat, icon: String, action: String, label: String, color: MacColor)] = [
            (last - fit.button * 1.5, 16, "text.wrap", "wrap-diff", "Wrap lines", flags.contains("w") ? .text : .codeActions),
            (last - fit.button / 2, 16, "action.copy", read ? "block:0:copy" : "copy-diff", read ? "Copy" : "Copy diff", .codeActions),
            (frame.right - 19, 14, "link.external", "open-changes:\(path)", "Open in Changes", .codeActions),
        ]
        if read {
            icons.append(PlacedIcon(rect: CGRect(x: frame.left + 12, y: mid - 8, width: 16, height: 16), name: MacAgentPaneMarks.icon(Self.editField(item, 7) ?? "file"),
                                    color: MacColor.muted.index))
            if flags.contains("o") {
                controls.append(PlacedControl(rect: CGRect(x: frame.left + 12, y: mid - 10, width: icon + fit.name, height: 20), action: "block:0:open", label: path))
            }
        }
        for button in buttons.prefix(plain ? 2 : 3).dropFirst(wraps ? 0 : 1) {
            let glyph = CGRect(x: button.x - button.size / 2, y: mid - button.size / 2, width: button.size, height: button.size)
            icons.append(PlacedIcon(rect: glyph, name: MacAgentPaneMarks.icon(button.icon), color: button.color.index))
            let side = button.action.hasPrefix("open-changes:") ? 26 : fit.button
            controls.append(PlacedControl(rect: CGRect(x: button.x - side / 2, y: mid - 13, width: side, height: 26), action: button.action,
                                          label: button.label, radius: 6, hover: MacColor.controlHover.index,
                                          pressed: MacColor.controlPressed.index).named())
        }
        // All of a name that is cut.
        let tips = long > fit.name ? [PlacedTip(rect: CGRect(x: nameLeft, y: top + head + 6, width: fit.name, height: 20), words: name)] : []
        return (top + head + 32, text.glyphs + added.glyphs + removed.glyphs, rects, icons, controls, tips)
    }

    /// The file row's flex line (conversation.css `.cv-edit-diff__header`: 12 and 6 in, 8 apart; the toggle, its 12 px
    /// chevron 4 before the name, shrinks; the counts and Open in Changes do not; Wrap lines and Copy, 26 each and
    /// side by side, shrink to their 16 px glyphs): when the row is short, the toggle and the two buttons give up the
    /// room by their widths (flex-shrink), the name to an ellipsis. The name's width and Wrap's and Copy's. `plain`: a row
    /// with no chevron and no Open in Changes; `wraps`: with Wrap lines.
    static func fileRowFit(name: CGFloat, counts: CGFloat, width: CGFloat, plain: Bool = false, wraps: Bool = true) -> (name: CGFloat, button: CGFloat) {
        let chevron: CGFloat = plain ? 0 : 16, toggle = chevron + name, room = width - 2 - 18, shrink: CGFloat = wraps ? 2 : 1
        let short = toggle + 8 + counts + 8 + 26 * (shrink + (plain ? 0 : 1)) - room
        guard short > 0 else { return (name, 26) }
        var button = 26 - short * 26 / (toggle + 26 * shrink)
        var shrunk = short * toggle / (toggle + 26 * shrink)
        if button < 16 { button = 16; shrunk = short - 10 * shrink }
        return (max(0, toggle - shrunk - chevron), button)
    }

    /// The card an edit's file stands in.
    struct DiffFrame {
        var left: CGFloat, right: CGFloat
        /// The edited-files card, or one of its own.
        var shared: Bool
        /// The hairline down a group's left side, which its files hang off (`.cv-tool-group`), 16 px from their cards.
        var hairline: CGFloat?
        /// The room under a card of its own.
        var below: CGFloat { shared ? 0 : 8 }
    }

    static func diffFrame(_ item: TranscriptItem, col: Column) -> DiffFrame {
        let flags = editFlags(item), grouped = flags.contains("i")
        return DiffFrame(left: col.left + (grouped ? 16 : 0), right: col.right,
                         shared: !MacAgentPaneMarks.isFile(item) || flags.contains("c"), hairline: grouped ? col.left : nil)
    }

    /// A slice of the file's card, and its group's hairline beside it.
    func diffSlice(_ frame: DiffFrame, top: CGFloat = 0, height: CGFloat, opens: Bool = false, closes: Bool) -> [PlacedRect] {
        let outer = CGRect(x: frame.left, y: top, width: frame.right - frame.left, height: height)
        let corners: UInt8 = (opens ? 3 : 0) | (closes ? 12 : 0), radius: Float = frame.shared ? 10 : 12
        let inner = CGRect(x: outer.minX + 1, y: top + (opens ? 1 : 0), width: outer.width - 2,
                           height: height - (opens ? 1 : 0) - (closes ? 1 : 0))
        var rects = [PlacedRect(rect: outer, color: MacColor.cardRing.index, radius: corners == 0 ? 0 : radius, corners: corners),
                     PlacedRect(rect: inner, color: MacColor.editCard.index, radius: corners == 0 ? 0 : radius - 1, corners: corners)]
        if let line = frame.hairline {
            // Down the room over and under the card too.
            rects.append(PlacedRect(rect: CGRect(x: line, y: 0, width: 1, height: top + height + (closes ? frame.below : 0)),
                                    color: MacColor.rule.index))
        }
        return rects
    }

    /// The line numbers of a file's edits, in its title: how many digits the widest has, then the edits that show none (a
    /// fragment, whose place in its file is not known). Empty: none shows any.
    public static func numbers(digits: Int, bare: [Int]) -> String { ([digits] + bare).map(String.init).joined(separator: " ") }

    /// The room at the left of edit `edit`'s lines: a number column (`[data-column-number]`: 2 characters, the digits of
    /// the widest, at least 4, 1 more), or 4 px for the bar; then 2.
    private func diffGutter(_ item: TranscriptItem, edit: Int) -> (width: CGFloat, numbered: Bool) {
        let numbers = (Self.editField(item, 4) ?? "").split(separator: " ").compactMap { Int($0) }
        guard let digits = numbers.first, !numbers.dropFirst().contains(edit) else { return (6, false) }
        if Self.editFlags(item).contains("r") { return (Peek.numbers + CGFloat(digits) * codeAdvance + Peek.after, true) }
        return (CGFloat(3 + max(4, digits)) * codeAdvance + 2, true)
    }

    /// The lane under an edit's lines for the thumb of their box; lines that wrap have none.
    static func diffLane(_ flags: String) -> CGFloat { flags.contains("w") ? 0 : SidewaysBox.Thumb.code.lane }

    /// A diff line's height before its layout: what it will be, but for a line that wraps.
    func estimateDiff(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double {
        let flags = Self.editFlags(item), file = MacAgentPaneMarks.isFile(item), card = file || detail == .normal && MacAgentPaneMarks.isEdit(item)
        guard let line = block.patch, !flags.contains("f") else { return 0 }
        let lane = Double(Self.diffLane(flags)), last = block.flags.contains(.lastInItem)
        let below = Double(Self.diffFrame(item, col: column(context.width)).below)
        let foot = !last ? 0 : card ? lane + (flags.contains("j") ? 0 : below) : 16
        switch line.kind {
        case .code:
            let columns = Int((column(context.width).proseWidth - 24) / 7.23)
            let rows = flags.contains("w") ? TextLayoutEngine.estimatedLines(bytes: Int(block.end - block.start), newlines: 0, columns: max(20, columns)) : 1
            return Double(rows) * (flags.contains("r") ? Double(Peek.line) : 18) + foot
        case .hunk: return (flags.contains("r") ? Double(Peek.over) : line.number > 0 ? 24 : 0) + foot
        case .file: return line.number > 0 && card || last ? max(foot, card ? lane : 0) : 0
        case .empty: return card ? 30 + (last ? foot - lane : 0) : foot
        }
    }

    /// One line of an opened file.
    func editCardLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let flags = Self.editFlags(item)
        guard !flags.contains("f"), let line = block.patch else { return Self.empty }
        let frame = Self.diffFrame(item, col: col), last = block.flags.contains(.lastInItem), closes = last && !flags.contains("j")
        func laid(_ text: TextLayout?, height: CGFloat, rects: [PlacedRect] = [], glyphs: [PlacedGlyph] = [], sideways: SidewaysBox? = nil) -> LaidBlock {
            // A file that ends on a line with nothing to draw still closes its card.
            let height = closes ? max(height, 1) : height
            let whole = height + (closes ? frame.below : 0)
            guard height > 0 else { return Self.empty }
            let rects = diffSlice(frame, height: height, closes: closes) + edged(rects, frame, height: height, closes: closes)
            guard var text else {
                return LaidBlock(height: whole, glyphs: glyphs, rects: rects, lines: [], text: "", links: [], linkRanges: [], imageFrame: nil)
            }
            text.glyphs += glyphs
            return finish(text, height: whole, rects: rects, sideways: sideways)
        }
        let lane = Self.diffLane(flags), read = flags.contains("r")
        switch line.kind {
        case .hunk where read: return laid(nil, height: Peek.over + (last ? lane : 0))
        case .file: return laid(nil, height: line.number > 0 || last ? lane : 0)
        case .hunk:
            guard line.number > 0 else { return laid(nil, height: last ? lane : 0) }
            // `[data-separator="line-info"]`: its strip and words stay put while the lines scroll sideways.
            var words = DisplayBuilder()
            words.append("\(line.number) unmodified line\(line.number > 1 ? "s" : "")", font: Self.system(12, bold: false), color: MacColor.muted.index)
            let label = TextLayoutEngine.layout(words, fonts: context.fonts, left: frame.left + 17, top: 0, width: 100_000,
                                                lineHeight: .page(24), wrap: false)
            let strip = CGRect(x: frame.left, y: 0, width: frame.right - frame.left, height: 24)
            var rects = [PlacedRect(rect: strip, color: MacColor.diffSeparator.index),
                         PlacedRect(rect: strip.insetBy(dx: 8, dy: 0), color: MacColor.diffSeparator.index, radius: 6)]
            for index in rects.indices { rects[index].fades = true }
            return laid(nil, height: 24 + (last ? lane : 0), rects: rects, glyphs: label.glyphs)
        case .empty:
            // `.cv-edit-diff__empty`: 12 px muted words in the reading font, 8 over and under them, 12 in.
            var words = DisplayBuilder()
            words.append(Self.editField(item, 7) ?? "", font: Self.system(12, bold: false), color: MacColor.muted.index)
            let text = TextLayoutEngine.layout(words, fonts: context.fonts, left: frame.left + 12, top: 8,
                                               width: frame.right - frame.left - 24, lineHeight: .page(14))
            return laid(text, height: text.bottom + 8)
        case .code: break
        }
        let gutter = diffGutter(item, edit: line.edit), wraps = flags.contains("w")
        let left = frame.left + gutter.width, bytes = block.start..<block.end
        var mark = UInt8(ascii: " "), builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { text in
            let range = Int(bytes.lowerBound)..<min(Int(bytes.upperBound), text.count)
            if !range.isEmpty { mark = text[range.lowerBound] }
            // The +, - or space is drawn as the tint and the bar.
            appendSyntax(text, range.isEmpty ? range : (range.lowerBound + 1)..<range.upperBound,
                         language: Self.language(path: Self.editPath(item)), ink: context.ink, plain: .text, into: &builder)
        }
        builder.setTabs(every: Self.hanging(code))
        // `[data-line]`: a character of padding on each side; a line that wraps starts one further in and hangs two under itself.
        let inset = wraps ? 2 * codeAdvance : read ? 0 : codeAdvance, high = read ? Peek.line : 18
        let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left + inset, top: 0,
                                           width: frame.right - left - inset - codeAdvance, lineHeight: .page(high), wrap: wraps,
                                           hanging: wraps ? Self.hanging(code) : 0)
        let box = wraps ? nil : diffBox(text, left: left, right: frame.right, gutter: gutter.width, last: last, scrolls: true)
        var rects = diffTint(mark, frame: frame, gutter: gutter.width, height: text.bottom)
        for index in rects.indices { rects[index].fades = true }
        var number: [PlacedGlyph] = []
        if gutter.numbered, line.number > 0 {
            let string = String(line.number)
            var builder = DisplayBuilder()
            builder.append(string, font: code, color: (mark == UInt8(ascii: "+") ? MacColor.diffAddText : mark == UInt8(ascii: "-") ? .diffDeleteText : .muted).index)
            let end = read ? left - Peek.after : left - 2 - codeAdvance
            number = TextLayoutEngine.layout(builder, fonts: context.fonts, left: end - codeAdvance * CGFloat(string.utf8.count), top: 0,
                                             width: 1000, lineHeight: .page(high), wrap: false).glyphs
        }
        return laid(text, height: text.bottom + (last ? lane : 0), rects: rects, glyphs: number, sideways: box)
    }

    /// What a line draws across the whole card, over its ring; in the edited-files card the ring lies over it.
    private func edged(_ rects: [PlacedRect], _ frame: DiffFrame, height: CGFloat, closes: Bool) -> [PlacedRect] {
        guard frame.shared, !rects.isEmpty else { return rects }
        // Down to where the card's corners begin.
        let straight = closes ? max(0, height - 10) : height
        func sides(_ color: MacColor) -> [PlacedRect] {
            [frame.left, frame.right - 1].map { PlacedRect(rect: CGRect(x: $0, y: 0, width: 1, height: straight), color: color.index) }
        }
        return sides(.editCard) + rects + sides(.editCardEdge)
    }

    /// A changed line's tints, the lighter under its number, and the bar at its edge: solid green, or Pierre's dashes, 1 px
    /// on and 1 off.
    private func diffTint(_ mark: UInt8, frame: DiffFrame, gutter: CGFloat, height: CGFloat) -> [PlacedRect] {
        let added = mark == UInt8(ascii: "+")
        guard added || mark == UInt8(ascii: "-") else { return [] }
        let split = frame.left + gutter, bar: MacColor = added ? .diffAddText : .diffDeleteText
        let tints = [PlacedRect(rect: CGRect(x: frame.left, y: 0, width: gutter, height: height),
                                color: (added ? MacColor.diffAddGutter : .diffDeleteGutter).index),
                     PlacedRect(rect: CGRect(x: split, y: 0, width: frame.right - split, height: height),
                                color: (added ? MacColor.diffAddLine : .diffDeleteLine).index)]
        let whole = CGRect(x: frame.left, y: 0, width: 4, height: height)
        guard !added else { return tints + [PlacedRect(rect: whole, color: bar.index)] }
        return tints + [PlacedRect(rect: whole, color: MacColor.diffDeleteGap.index)] + stride(from: CGFloat(0), to: height, by: 2).map {
            PlacedRect(rect: CGRect(x: frame.left, y: $0, width: 4, height: 1), color: bar.index)
        }
    }

    /// The box an edit's unwrapped lines scroll sideways in together: from the gutter to the card's edge, the thumb under the
    /// last line, the right edge fading while more lies past it (sideways.ts `PIERRE_BLOCK_CSS`). A hunk's own line does
    /// not scroll in it (`scrolls`).
    func diffBox(_ text: TextLayout, left: CGFloat, right: CGFloat, gutter: CGFloat = 6, last: Bool, scrolls: Bool) -> SidewaysBox {
        let lane = last ? SidewaysBox.Thumb.code.lane : 0
        var box = SidewaysBox(rect: CGRect(x: left, y: 0, width: right - left, height: text.bottom + lane),
                              content: scrolls ? 2 * codeAdvance + text.maxLineWidth : 0, key: 0, edges: .fadeRight(32),
                              thumb: last ? .code : nil, shared: 0..<(scrolls ? text.glyphs.count : 0))
        box.gutter = gutter
        return box
    }

    /// A line's code in the colours the page read for it (`ink`), or until it did in the file language's (the code fences'
    /// tokenizer, ``MacAgentPaneSyntax``). `italics`: a comment is italic, as a code card draws it. What has no colour of its own is
    /// `plain`: a code card's is a little off the text's, an edit's is the text's (diffTheme.ts `fg`).
    func appendSyntax(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, language: CodeLanguage, ink: ArraySlice<CodeInk.Run>?,
                      italics: Bool = false, plain: MacColor = .codeText, into builder: inout DisplayBuilder) {
        if range.isEmpty { builder.append(" ", font: code, color: plain.index); return }
        var at = range.lowerBound
        if let ink {
            for run in ink {
                let end = min(at + Int(run.length), range.upperBound)
                guard end > at else { continue }
                builder.append(bytes: bytes, at..<end, font: run.bold ? codeBold : run.italic ? codeItalic : code,
                               color: (MacAgentPanePalette.ink(run.color) ?? plain).index)
                at = end
            }
            if range.upperBound > at { builder.append(bytes: bytes, at..<range.upperBound, font: code, color: plain.index) }
            return
        }
        for (token, role) in MacAgentPaneSyntax.tokens(bytes, range, language: language) {
            if token.lowerBound > at { builder.append(bytes: bytes, at..<token.lowerBound, font: code, color: plain.index) }
            builder.append(bytes: bytes, token, font: italics && role == .comment ? codeItalic : code,
                           color: MacAgentPanePalette.syntax(role).index)
            at = token.upperBound
        }
        if range.upperBound > at { builder.append(bytes: bytes, at..<range.upperBound, font: code, color: plain.index) }
    }

    /// The file a patch is of, from its `--- a/<path>` line, or its `+++ b/<path>` one for a file it makes.
    public static func diffPath(_ text: [UInt8]) -> String {
        let lines = text.split(separator: UInt8(ascii: "\n"), maxSplits: 3).prefix(3).map { String(decoding: $0, as: UTF8.self) }
        for prefix in ["--- a/", "+++ b/", "--- "] {
            if let line = lines.first(where: { $0.hasPrefix(prefix) }) { return String(line.dropFirst(prefix.count)) }
        }
        return lines.first ?? ""
    }

    /// A file's language by its extension, as the pane picks its diff grammar.
    static func language(path: String) -> CodeLanguage {
        switch (path as NSString).pathExtension.lowercased() {
        case "rs": .rust
        case "swift": .swift
        case "ts", "tsx", "js", "jsx", "mjs", "cjs": .typescript
        case "py": .python
        case "sh", "bash", "zsh": .shell
        case "json": .json
        case "go": .go
        case "c", "h", "cc", "cpp", "m", "mm", "zig": .c
        default: .plain
        }
    }
}
