import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// An opened `Edited <file>` card's file (EditedFilesCard.tsx, EditDiff.tsx `flat collapsible`, conversation.css
/// `.cv-edit-diff`), measured off the React pane at 1x (verify 9fd0e4ac diff-open-dark): under the card's 64 px head a
/// 1 px rule, a 32 px file row (a 12 px chevron 12 in, the path 13/20 4 after it, the counts 8 after the path; Wrap,
/// Copy and Open centred 71.5, 46 and 18.5 from the card's right edge), another rule, then the file's lines: 12/18 mono
/// 14 in, coloured by the file's language, an added line on a green tint with a 3.5 px bar on the card's edge, a
/// removed one on a red tint with a dashed bar; the last line 5 above the card's bottom ring. The patch's `---`,
/// `+++` and first `@@` lines are the file row (React draws no hunk header for a file's first hunk).
///
/// The card's title carries what its blocks cannot see (a block is laid out with only its own line), unit-separated:
/// `Edited <file>`, `+N`, `-M`, the flags (`f`: the reader folded the file to its row; `w`: its lines wrap), the
/// file's first hunk header, and its path.
extension MacAgentPanePresenter {
    private static func editField(_ item: TranscriptItem, _ index: Int) -> String? {
        let parts = MacAgentPaneMarks.title(item).split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false)
        return parts.count > index ? String(parts[index]) : nil
    }

    public static func editFlags(_ item: TranscriptItem) -> String { editField(item, 3) ?? "" }

    /// The words on an edit card's Undo, when its host names them (``MacAgentPaneMarks/edit``).
    static func editUndo(_ item: TranscriptItem) -> String? { editField(item, 6) }

    /// The card's file: its title's path, else (a whole item) its patch's `---` line.
    static func editPath(_ item: TranscriptItem) -> String { editField(item, 5) ?? diffPath(item.text) }

    /// The file row and its rules under an opened card's `head` px head at `top`; `height` is where the lines start.
    func editFileRow(_ item: TranscriptItem, top: CGFloat, head: CGFloat, col: Column, context: BlockLayoutContext)
        -> (height: CGFloat, glyphs: [PlacedGlyph], rects: [PlacedRect], icons: [PlacedIcon], controls: [PlacedControl]) {
        let flags = Self.editFlags(item), folded = flags.contains("f")
        let parts = MacAgentPaneMarks.title(item).split(separator: Character(MacAgentPaneMarks.field), omittingEmptySubsequences: false)
        let inner = col.right - col.left - 2
        var rects = [PlacedRect(rect: CGRect(x: col.left + 1, y: top + head - 1, width: inner, height: 1), color: MacColor.editCardRing.index)]
        if !folded {
            rects.append(PlacedRect(rect: CGRect(x: col.left + 1, y: top + head + 31, width: inner, height: 1), color: MacColor.editCardRing.index))
        }
        let path = Self.editPath(item)
        func laid(_ string: String, _ color: MacColor) -> TextLayout {
            var builder = DisplayBuilder()
            builder.append(string, font: row, color: color.index)
            return TextLayoutEngine.layout(builder, fonts: context.fonts, left: 0, top: top + head + 6, width: 100_000,
                                           lineHeight: .fixed(20), wrap: false)
        }
        var added = laid(parts.count > 1 ? String(parts[1]) : "", .diffAddCount)
        var removed = laid(parts.count > 2 ? String(parts[2]) : "", .diffDeleteCount)
        let fit = Self.fileRowFit(name: laid(path, .codeText).maxLineWidth,
                                  counts: added.maxLineWidth + 8 + removed.maxLineWidth, width: col.right - col.left)
        // A file under its own line (`s`) never folds and opens nowhere: no chevron, no Open in Changes.
        let plain = flags.contains("s"), nameLeft = col.left + (plain ? 12 : 28), shift: CGFloat = plain ? 27.5 : 0
        let text = ellipsized(path, font: row, color: MacColor.codeText.index, left: nameLeft, top: top + head + 6,
                              width: fit.name, context: context)
        added.offset(dx: nameLeft + fit.name + 8, dy: 0)
        removed.offset(dx: nameLeft + fit.name + 8 + added.maxLineWidth + 8, dy: 0)
        let mid = top + head + 16
        var icons = plain ? [] : [
            PlacedIcon(rect: CGRect(x: col.left + 12, y: mid - 6, width: 12, height: 12),
                       name: MacAgentPaneMarks.icon(folded ? "disclosure.collapsed" : "disclosure.expanded"),
                       color: MacColor.muted.index),
        ]
        var controls = plain ? [] : [
            PlacedControl(rect: CGRect(x: col.left + 8, y: top + head + 2, width: text.maxLineWidth + 24, height: 28),
                          action: "toggle-file", label: path, radius: 6),
        ]
        // `cornerAction()` buttons, 26 px around each glyph: Wrap lines (on: the glyph at full ink), Copy diff, Open in
        // Changes (`link.external` at 14).
        let buttons: [(x: CGFloat, size: CGFloat, icon: String, action: String, label: String, color: MacColor)] = [
            (col.right - 32.5 - fit.button * 1.5 + shift, 16, "text.wrap", "wrap-diff", "Wrap lines",
             flags.contains("w") ? .text : .codeActions),
            (col.right - 32.5 - fit.button / 2 + shift, 16, "action.copy", "copy-diff", "Copy diff", .codeActions),
            (col.right - 18.5, 14, "link.external", "open-changes:\(path)", "Open in Changes", .codeActions),
        ]
        for button in buttons.prefix(plain ? 2 : 3) {
            let glyph = CGRect(x: button.x - button.size / 2, y: mid - button.size / 2, width: button.size, height: button.size)
            icons.append(PlacedIcon(rect: glyph, name: MacAgentPaneMarks.icon(button.icon), color: button.color.index))
            let side = button.action.hasPrefix("open-changes:") ? 26 : fit.button
            controls.append(PlacedControl(rect: CGRect(x: button.x - side / 2, y: mid - 13, width: side, height: 26), action: button.action,
                                          label: button.label, radius: 6, hover: MacColor.controlHover.index,
                                          pressed: MacColor.controlPressed.index))
        }
        return (top + head + 32, text.glyphs + added.glyphs + removed.glyphs, rects, icons, controls)
    }

    /// The file row's flex line (conversation.css `.cv-edit-diff__header`: 12 and 6 in, 8 apart; the toggle, its 12 px
    /// chevron 4 before the name, shrinks; the counts and Open in Changes do not; Wrap lines and Copy, 26 each and
    /// side by side, shrink to their 16 px glyphs): when the row is short, the toggle and the two buttons give up the
    /// room by their widths (flex-shrink), the name to an ellipsis. The name's width and Wrap's and Copy's.
    static func fileRowFit(name: CGFloat, counts: CGFloat, width: CGFloat) -> (name: CGFloat, button: CGFloat) {
        let toggle = 16 + name, room = width - 2 - 18
        let short = toggle + 8 + counts + 8 + 26 * 3 - room
        guard short > 0 else { return (name, 26) }
        var button = 26 - short * 26 / (toggle + 52)
        var shrunk = short * toggle / (toggle + 52)
        if button < 16 { button = 16; shrunk = short - 20 }
        return (max(0, toggle - shrunk - 16), button)
    }

    /// One line of an opened card's file.
    func editCardLine(_ block: Block, item: TranscriptItem, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let flags = Self.editFlags(item)
        if flags.contains("f") { return Self.empty }
        let language = Self.language(path: Self.editPath(item))
        let last = block.flags.contains(.lastInItem) && !flags.contains("j"), firstHunk = Array((Self.editField(item, 4) ?? "").utf8)
        return item.text.withUnsafeBufferPointer { bytes -> LaidBlock in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            let mark = range.isEmpty ? UInt8(ascii: " ") : bytes[range.lowerBound]
            let isFirstHunk = mark == UInt8(ascii: "@")
                && (Self.followsFileHeader(bytes, range.lowerBound) || bytes[range].elementsEqual(firstHunk))
            if Self.isPatchHeader(bytes, range) || isFirstHunk {
                return last ? closing(col: col) : Self.empty
            }
            let hunk = mark == UInt8(ascii: "@")
            var builder = DisplayBuilder()
            if hunk {
                builder.append(bytes: bytes, range, font: code, color: MacColor.muted.index)
            } else {
                appendSyntax(bytes, range.isEmpty ? range : (range.lowerBound + 1)..<range.upperBound, language: language, into: &builder)
            }
            builder.setTabs(every: Self.hanging(code))
            let wraps = flags.contains("w")
            let text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.left + 14, top: 0,
                                               width: col.right - col.left - 28, lineHeight: .fixed(hunk ? 24 : 18), wrap: wraps)
            let height = text.bottom
            let box = wraps ? nil : diffBox(text, left: col.left + 14 - Self.diffPad, right: col.right - 1, last: last, scrolls: !hunk)
            var rects = editSlice(height: height + (last ? 6 : 0), col: col, last: last)
            let tint: MacColor? = mark == UInt8(ascii: "+") ? .diffAddLine : mark == UInt8(ascii: "-") ? .diffDeleteLine : nil
            if let tint {
                rects.append(PlacedRect(rect: CGRect(x: col.left + 1, y: 0, width: col.right - col.left - 2, height: height), color: tint.index))
                rects[rects.count - 1].fades = box != nil
            }
            if mark == UInt8(ascii: "+") {
                rects.append(PlacedRect(rect: CGRect(x: col.left, y: 0, width: 3.5, height: height), color: MacColor.diffAddText.index))
            } else if mark == UInt8(ascii: "-") {
                // Pierre's removed-line bar is dashed: 1 px on, 1 px off.
                for y in stride(from: CGFloat(0), to: height, by: 2) {
                    rects.append(PlacedRect(rect: CGRect(x: col.left, y: y, width: 3.5, height: 1), color: MacColor.diffDeleteText.index))
                }
            }
            return finish(text, height: height + (last ? 6 : 0), rects: rects, sideways: box)
        }
    }

    /// The room on each side of an edit's line inside the box it scrolls in (Pierre's `[data-line]` padding, a character).
    static var diffPad: CGFloat { 7 }

    /// The box an edit's unwrapped lines scroll sideways in together: from the bar at the card's edge to its ring, the
    /// thumb under the last line, the right edge fading while more lies past it (diffTheme.ts). A hunk's own line does
    /// not scroll in it (`scrolls`).
    func diffBox(_ text: TextLayout, left: CGFloat, right: CGFloat, last: Bool, scrolls: Bool) -> SidewaysBox {
        let lane = last ? SidewaysBox.Thumb.code.lane : 0
        var box = SidewaysBox(rect: CGRect(x: left, y: 0, width: right - left, height: text.bottom + lane),
                              content: scrolls ? 2 * Self.diffPad + text.maxLineWidth : 0, key: 0, edges: .fadeRight(32),
                              thumb: last ? .code : nil, shared: 0..<(scrolls ? text.glyphs.count : 0))
        box.gutter = 6
        return box
    }

    /// A line's code in the file language's colours (the code fences' tokenizer, ``MacAgentPaneSyntax``). `italics`: a
    /// comment is italic, as a code card draws it.
    func appendSyntax(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, language: CodeLanguage, italics: Bool = false,
                      into builder: inout DisplayBuilder) {
        if range.isEmpty { builder.append(" ", font: code, color: MacColor.codeText.index); return }
        var at = range.lowerBound
        for (token, role) in MacAgentPaneSyntax.tokens(bytes, range, language: language) {
            if token.lowerBound > at { builder.append(bytes: bytes, at..<token.lowerBound, font: code, color: MacColor.codeText.index) }
            builder.append(bytes: bytes, token, font: italics && role == .comment ? codeItalic : code,
                           color: MacAgentPanePalette.syntax(role).index)
            at = token.upperBound
        }
        if range.upperBound > at { builder.append(bytes: bytes, at..<range.upperBound, font: code, color: MacColor.codeText.index) }
    }

    /// The card's sides under its file row, closed at the bottom (radius 10) on its last line.
    private func editSlice(height: CGFloat, col: Column, last: Bool) -> [PlacedRect] {
        let outer = CGRect(x: col.left, y: 0, width: col.right - col.left, height: height)
        let inner = CGRect(x: col.left + 1, y: 0, width: outer.width - 2, height: height - (last ? 1 : 0))
        return [PlacedRect(rect: outer, color: MacColor.editCardRing.index, radius: last ? 10 : 0, corners: last ? 12 : 0),
                PlacedRect(rect: inner, color: MacColor.editCard.index, radius: last ? 9 : 0, corners: last ? 12 : 0)]
    }

    /// A card whose last line is a header: its bottom 5 px and ring.
    private func closing(col: Column) -> LaidBlock {
        LaidBlock(height: 6, glyphs: [], rects: editSlice(height: 6, col: col, last: true), lines: [], text: "", links: [],
                  linkRanges: [], imageFrame: nil)
    }

    static func isPatchHeader(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Bool {
        guard range.count >= 3 else { return false }
        let mark = bytes[range.lowerBound]
        return (mark == UInt8(ascii: "+") || mark == UInt8(ascii: "-")) && bytes[range.lowerBound + 1] == mark
            && bytes[range.lowerBound + 2] == mark
    }

    /// Whether the line at `start` follows the patch's `+++` line (the file's first hunk header).
    static func followsFileHeader(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int) -> Bool {
        guard start >= 2 else { return false }
        var lineStart = start - 1
        while lineStart > 0, bytes[lineStart - 1] != UInt8(ascii: "\n") { lineStart -= 1 }
        return start - lineStart >= 4 && bytes[lineStart] == UInt8(ascii: "+") && bytes[lineStart + 1] == UInt8(ascii: "+")
            && bytes[lineStart + 2] == UInt8(ascii: "+")
    }

    /// The file a patch is of, from its `--- a/<path>` line.
    public static func diffPath(_ text: [UInt8]) -> String {
        let first = text.prefix { $0 != UInt8(ascii: "\n") }
        var line = String(decoding: first, as: UTF8.self)
        for prefix in ["--- a/", "--- "] where line.hasPrefix(prefix) { line.removeFirst(prefix.count); break }
        return line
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
