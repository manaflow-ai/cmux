import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// An opened shell call's Shell card (ShellBlock.tsx, conversation.css `.cv-shell`), measured off the React pane at
/// 1x (verify 215a408f tool-open-3): the card 8 under its row, padded 12, its 1 px ring and fill a code card's; the
/// "Shell" label 13/20 muted with Copy at its end; the command 12/18 mono 39 under the card's top, its `$` muted, its
/// program blue and flags purple (ShellCommand); a 1 px rule 9 under the command; the output 8 under the rule, 12/18
/// muted, 12 above the card's bottom. The row's header block draws the card down to the output; each output line is
/// one slice of it (``shellOutputLine``). Wrap lines (`WrapButton kind="output"`) sits left of Copy, as on a code
/// card, drawn only while the pointer is over the card (`.cv-shell:hover .cv-shell__wrap`): the output wraps unless
/// it is a table (blockWrap.ts `outputWraps`), and the button flips that. Unwrapped, lines longer than the card scroll
/// sideways in it, fading out over the last 32 px (`.cv-shell__body[data-more-right]`'s mask).
extension MacAgentPanePresenter {
    /// The card's top part under a row ending at `rowBottom`: the header block's height and its drawing.
    func shellCard(command: String, rowBottom: CGFloat, hasOutput: Bool, col: Column, context: BlockLayoutContext)
        -> (height: CGFloat, glyphs: [PlacedGlyph], rects: [PlacedRect], icons: [PlacedIcon], controls: [PlacedControl]) {
        let cardTop = rowBottom + 8, left = col.left + 12, width = col.right - col.left - 24
        var header = DisplayBuilder()
        header.append("Shell", font: row, color: MacColor.muted.index)
        let title = TextLayoutEngine.layout(header, fonts: context.fonts, left: left, top: cardTop + 12, width: width,
                                            lineHeight: .fixed(20), wrap: false)
        var line = DisplayBuilder()
        line.append("$ ", font: code, color: MacColor.muted.index)
        for (word, role) in Self.shellWords(command) {
            line.append(word, font: code, color: (role.map(MacAgentPanePalette.syntax) ?? .text).index)
        }
        let commandLine = TextLayoutEngine.layout(line, fonts: context.fonts, left: left, top: cardTop + 39, width: width,
                                                  lineHeight: .fixed(18), wrap: true, hanging: Self.hanging(code))
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        // Copy takes the output (`CopyButton text={raw.text}`), drawn only when there is some.
        if hasOutput {
            let copy = CGRect(x: col.right - 27, y: cardTop + 14, width: 16, height: 16), wrap = copy.offsetBy(dx: -34, dy: 0)
            icons.append(PlacedIcon(rect: copy, name: MacAgentPaneMarks.icon("action.copy"), color: MacColor.codeActions.index))
            controls.append(PlacedControl(rect: copy.insetBy(dx: -5, dy: -5), action: "copy-shell", label: "Copy", radius: 6,
                                          hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index))
            icons.append(PlacedIcon(rect: wrap, name: MacAgentPaneMarks.icon("text.wrap"), color: MacColor.codeActions.index,
                                    revealsOnHover: true))
            controls.append(PlacedControl(rect: wrap.insetBy(dx: -5, dy: -5), action: "wrap", label: "Wrap lines", radius: 6,
                                          hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index))
        }
        let ruleY = commandLine.bottom + 9
        let bottom = hasOutput ? ruleY + 8 : commandLine.bottom + 12
        var rects = shellSlice(CGRect(x: col.left, y: cardTop, width: col.right - col.left, height: bottom - cardTop),
                               top: true, bottom: !hasOutput)
        if hasOutput {
            rects.append(PlacedRect(rect: CGRect(x: left, y: ruleY, width: width, height: 1), color: MacColor.shellLine.index))
        }
        return (hasOutput ? bottom : bottom + 8, title.glyphs + commandLine.glyphs, rects, icons, controls)
    }

    /// Whether an opened call's output wraps: a table's does not, until the reader flips it.
    static func wrapsOutput(_ shell: (command: String, label: String, flipped: Bool, table: Bool)) -> Bool { shell.table == shell.flipped }

    public func keepsLane(_ item: TranscriptItem) -> Bool {
        opened(item) && MacAgentPaneMarks.shell(item).map { !Self.wrapsOutput($0) } == true
    }

    /// One output line of a Shell card: 12/18 mono muted, 12 in; the last closes the card 12 under it and keeps 8
    /// below, as a row's own room. Unwrapped, the lines scroll sideways together between the card's paddings, their right
    /// edge fading while more lies past it, over an 8 px lane for the thumb (`.cv-shell__body[data-cmux-sideways]`).
    func shellOutputLine(_ text: TextLayout, wraps: Bool, live: Bool, last: Bool, col: Column, context: BlockLayoutContext) -> LaidBlock {
        var box: SidewaysBox?, lane: CGFloat = 0
        if !wraps {
            let width = col.right - col.left - 24, thumb = SidewaysBox.Thumb.page
            if last { lane = Self.shellLane(live: live, runWidth: max(context.runWidth, text.maxLineWidth), col: col) }
            box = SidewaysBox(rect: CGRect(x: col.left + 12, y: 0, width: width, height: text.bottom + lane),
                              content: text.maxLineWidth, key: 0, edges: .fadeRight(32), thumb: lane > 0 ? thumb : nil,
                              shared: 0..<text.glyphs.count)
        }
        let bottom = text.bottom + lane + (last ? 12 : 0)
        let rects = shellSlice(CGRect(x: col.left, y: 0, width: col.right - col.left, height: bottom), top: false, bottom: last)
        return finish(text, height: bottom + (last ? 8 : 0), rects: rects, sideways: box)
    }

    /// The room under unwrapped output for the thumb: while a line runs past the card, and all the while its command runs,
    /// so a line that starts or stops running past moves nothing (`.cv-shell__body[data-live]`).
    static func shellLane(live: Bool, runWidth: CGFloat, col: Column) -> CGFloat {
        live || runWidth > col.right - col.left - 24 + 0.5 ? SidewaysBox.Thumb.page.lane : 0
    }

    /// The box a call's output or an edit's lines scroll in once they are more than eight rows tall (blockPartsModel.ts
    /// `PREVIEW_LINES`; an edit counts its lines, not its rows), its foot fading out while more lies under it. A Shell
    /// card's keeps a swipe at its end to itself and stays at its newest line while its command runs. An `Edited` card
    /// shows its files' lines whole.
    public func lineBox(_ item: TranscriptItem, context: BlockLayoutContext) -> ScrollBoxRule? {
        guard opened(item), !MacAgentPaneMarks.isCard(item), !MacAgentPaneMarks.isHidden(item) else { return nil }
        let col = column(context.width)
        var rule = ScrollBoxRule(height: 8 * 18)
        rule.left = Double(col.left)
        rule.right = Double(col.right)
        rule.fadeBottom = 28
        // Under the last line: its lane or padding, what the card keeps below that, and the row's own room.
        if item.kind == .diff {
            if detail == .normal && MacAgentPaneMarks.title(item).hasPrefix("Edited ") || !Self.isLongDiff(item.text) { return nil }
            rule.under = Double(SidewaysBox.Thumb.code.lane)
            rule.foot = 16
        } else if let shell = MacAgentPaneMarks.shell(item) {
            let live = item.status == .running
            rule.under = Self.wrapsOutput(shell) ? 0 : Double(Self.shellLane(live: live, runWidth: context.runWidth, col: col))
            rule.foot = rule.under + 20
            rule.contains = true
            rule.follows = live
        } else {
            rule.over = 8
            rule.under = 8
            rule.foot = 16
        }
        return rule
    }

    /// Whether an edit has more than eight lines, its headers and the hunks' own lines aside.
    static func isLongDiff(_ patch: [UInt8]) -> Bool {
        patch.withUnsafeBufferPointer { bytes in
            var lines = 0, start = 0
            while start < bytes.count, lines <= 8 {
                let end = bytes[start...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.count
                if end > start, bytes[start] != UInt8(ascii: "@"), !isPatchHeader(bytes, start..<end) { lines += 1 }
                start = end + 1
            }
            return lines > 8
        }
    }

    /// Whether a Shell card's output wraps before the reader flips it (blockWrap.ts `outputWraps`): everything but
    /// a table, which is at least two of its first 200 printed rows with a column gap (two spaces or a tab between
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

    /// A slice of the card: `.cv-shell`'s 1 px inset ring (`--cv-look-card-ring`) around the card fill, radius 12.
    private func shellSlice(_ outer: CGRect, top: Bool, bottom: Bool) -> [PlacedRect] {
        let corners: UInt8 = (top ? 3 : 0) | (bottom ? 12 : 0)
        let inner = CGRect(x: outer.minX + 1, y: outer.minY + (top ? 1 : 0), width: outer.width - 2,
                           height: outer.height - (top ? 1 : 0) - (bottom ? 1 : 0))
        return [PlacedRect(rect: outer, color: MacColor.shellLine.index, radius: corners == 0 ? 0 : 12, corners: corners),
                PlacedRect(rect: inner, color: MacColor.card.index, radius: corners == 0 ? 0 : 11, corners: corners)]
    }

    /// A wrapped command or output line's hang (`.cv-line`: `padding-inline-start: 2ch; text-indent: -2ch`): two of
    /// the mono font's `0` advances.
    static func hanging(_ font: CTFont) -> CGFloat {
        var character: UniChar = 0x30, glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1) else { return 0 }
        return 2 * CGFloat(CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1))
    }

    /// The command's words by role, as ShellCommand colours them: each command's program (first word, and the first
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
