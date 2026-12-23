import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

extension MacAgentPanePresenter {
    /// A tool or edit row (ToolRow.tsx, cc:4125-6470): 32 px, a 16 px glyph, then the label ("Ran cargo test",
    /// "Edited layout.rs", "Read screenshot.png") at 13/20 in the activity color; a failed call says so in red.
    /// `page`: the same line as the page drew it, its words and counts, and a time that ticks (``MacAgentPanePageRow``).
    func toolRow(_ item: TranscriptItem, page: MacAgentPanePageRow?, top: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        let (verb, icon) = page.map { ($0.label, $0.icon) } ?? Self.rowLabel(item)
        // One record's own picture, or all that a page's line has.
        let picture = item.imageSize.width > 0 && item.imageSize.height > 0, shots = item.pictures
        let shell = MacAgentPaneMarks.shell(item)
        let discloses = page?.toggles ?? ((context.itemLength > 0 || picture || shell != nil) && detail == .normal)
        // One line, as `.cv-command__text` (`white-space: nowrap`, `text-overflow: ellipsis`): the label takes the
        // ellipsis; its counts (`.cv-tool__counts`: 8 after it, 4 apart, figures of one width) and "failed" (`.cv-tool__failed`)
        // after them are never cut, then the chevron and a closed picture's chip.
        let failed = page?.word ?? (item.status == .failed ? "failed" : ""), counting = Self.tabular(13, bold: false)
        var after = (page?.counts ?? []).enumerated().map { at, count in
            (room: CGFloat(at == 0 ? 8 : 4), words: count, font: counting, color: count.hasPrefix("+") ? MacColor.diffAddCount : .diffDeleteCount)
        }
        if !failed.isEmpty { after.append((room: 3.9, words: failed, font: row, color: .failure)) }
        // The opened edit card's header (cc:2419-2538): margin 4 0 8, 32 px, the card fill and ring.
        let isCard = detail == .verbose && item.kind == .diff, rowTop = top + (isCard ? 4 : 0)
        // A closed picture's chip stands after the line, which ends 8 before it.
        let chip = (picture || !shots.isEmpty) && !opened(item), end = chip ? col.right - 42 : col.right
        let marks = page.map { callEnd($0, right: end, top: rowTop, context: context) } ?? CallEnd()
        let trail = after.reduce(marks.room) { $0 + $1.room + Self.lineWidth($1.words, $1.font) }
        let room = col.proseWidth - 24 - trail - (discloses ? Self.chevronRoom : 0) - (chip ? 42 : 0)
        // An opened thought is prose from its row on: its line whole, in the text's tone (`.cv-thought__preview.is-open`).
        let prose = page?.thought == true && opened(item) && item.status != .running
        var builder = DisplayBuilder()
        let face = page?.heading == true ? Self.system(13, bold: true) : row
        let said = prose ? verb : Self.oneLine(verb, font: face, width: room)
        builder.append(said, font: face,
                       color: (prose && page?.heading != true ? MacColor.text : prose || item.status == .running ? .muted : .activity).index)
        for part in after {
            Self.space(part.room, font: row, color: part.color, to: &builder)
            builder.append(part.words, font: part.font, color: part.color.index)
        }
        var rects: [PlacedRect] = []
        if isCard {
            rects += card(CGRect(x: col.left, y: rowTop, width: col.right - col.left, height: 32), top: true, bottom: false)
        }
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: col.proseLeft + 24, top: rowTop + 6,
                                           width: col.proseWidth - 24 - (prose ? Self.chevronRoom + marks.room : 0), lineHeight: .page(20), wrap: prose)
        var icons = [PlacedIcon(rect: CGRect(x: col.proseLeft, y: rowTop + 8, width: 16, height: 16),
                                name: MacAgentPaneMarks.icon(icon), color: MacColor.activity.index)]
        // A row with output opens and closes on a press (ToolRow.tsx: the row is its disclosure button).
        var controls: [PlacedControl] = []
        // A call that returned an image (a read of a picture): a 34 x 24 chip at the row's edge, the picture itself
        // (at most 320 wide, 4 above and 8 below) once the row opens (ToolVisualPreview.tsx, ToolRow.tsx ToolImages).
        // An opened thought's text goes on at its line's own pitch: the line is centred in a taller row, and the text takes
        // that back.
        let answers = context.itemLength > 0 || item.leaves != nil, holds = shell != nil || picture || answers
        var height = prose ? text.bottom + (page?.gap == true ? 20 : 0) : rowTop + 32
        if opened(item) { height += Self.foldAir(item, page: page, holds: holds) }
        var imageFrame: CGRect?
        var glyphs: [PlacedGlyph] = [], drawn = DrawnPieces()
        if chip, let first = shots.first {
            self.chip(first, right: col.right, top: rowTop, into: &drawn)
        } else if !shots.isEmpty {
            // 4 under the line, and 8 over what comes next: its own card has 4 of them.
            height = self.shots(shots, top: height + 4, left: col.proseLeft, width: col.proseWidth, context: context, into: &drawn)
                + (shell != nil || item.kind == .tool && answers && page?.thought != true ? 4 : 8)
        }
        if let shell, opened(item) {
            let card = shellCard(item, command: shell.command, page: page, rowBottom: height, hasOutput: context.itemLength > 0,
                                 col: col, context: context)
            height = card.height
            glyphs += card.glyphs
            rects += card.rects
            icons += card.icons
            controls += card.controls
        } else if picture, opened(item) {
            let width = min(320, col.proseWidth, item.imageSize.width)
            imageFrame = CGRect(x: col.proseLeft, y: height + 4, width: width, height: width * item.imageSize.height / item.imageSize.width)
            height = (imageFrame?.maxY ?? height) + 8
        } else if picture {
            // As a page's (`chip(_:right:top:into:)`).
            imageFrame = CGRect(x: col.right - 34, y: rowTop + 4, width: 34, height: 24)
        }
        if item.kind == .tool, shell == nil, opened(item), answers, page?.thought != true {
            let output = outputTop(item, rowBottom: height, col: col)
            height = output.height
            rects += output.rects
            if let button = output.button {
                icons.append(button.icon)
                controls.append(button.control)
            }
        }
        if discloses {
            let open = MacAgentPaneMarks.isOpen(item)
            icons.append(Self.chevron(after: col.proseLeft + 24 + text.maxLineWidth, mid: rowTop + 16, open: open))
            // As far as the column goes, or to its picture's chip, which is not of the line (`.cv-tool-with-visual > .cv-tool`). Its
            // words light under the pointer; its icon, its chevron and what has a colour of its own stay.
            let high = max(32, text.bottom - rowTop), words = [verb, page?.marks.fresh, page?.marks.approved].compactMap(\.self).filter { !$0.isEmpty }
            controls.append(openingLine(CGRect(x: col.proseLeft, y: rowTop, width: end - col.proseLeft, height: high), label: words.joined(separator: ", "),
                                        lit: CGRect(x: col.proseLeft + 24, y: rowTop, width: Self.lineWidth(said, face), height: high)))
        }
        if let (place, line) = marks.page, let page {
            // It is on the line, whose words light with it too, and a press on it never opens that.
            var under = line
            under.pointed = (.control(controls.count), true)
            rects.append(under)
            var opens = PlacedControl(rect: place, action: "press:page", label: page.marks.opens, radius: 4, hoverInk: discloses ? MacColor.text.index : TranscriptPalette.clear)
            opens.lit = controls.last?.lit
            controls.append(opens)
        }
        let facts = Self.facts(item.facts, in: text, label: said.utf16.count, color: discloses ? .text : .activity)
        rects += facts.lines
        text.glyphs += marks.glyphs + glyphs
        // The chip crops to cover at the picture's radius 8; the opened picture keeps its shape at `.cv-thumb`'s 10.
        return finish(text, height: height, rects: rects + marks.rects, icons: icons + marks.icons, imageFrame: imageFrame, controls: controls,
                      imageRadius: chip ? 8 : 10, imageFills: chip, imageOutline: chip ? MacColor.mediaOutline.index : TranscriptPalette.clear,
                      changesAt: page?.nextTick(after: context.now), tips: marks.tips, anchors: facts.anchors).with(drawn)
    }

    /// The parts `ranges` of a line's label (its first `label` UTF-16 units; cut, its end is not drawn) that a card says more of
    /// (`.cv-tool__file`): the box of each one's letters, and the line under it while the pointer is on it, in the colour they have then.
    private static func facts(_ ranges: [Range<Int>], in text: TextLayout, label: Int, color: MacColor) -> (anchors: [PlacedAnchor], lines: [PlacedRect]) {
        var anchors: [PlacedAnchor] = [], lines: [PlacedRect] = []
        for (index, range) in ranges.enumerated() {
            guard let piece = RichWords.pieces(of: NSRange(range.clamped(to: 0..<label)), in: text.lines).first else { continue }
            anchors.append(PlacedAnchor(on: .words(index), rect: CGRect(x: piece.x, y: piece.line.origin.y - 13, width: piece.width, height: 16)))
            var line = PlacedRect(rect: CGRect(x: piece.x, y: piece.line.origin.y + 2, width: piece.width, height: 1), color: color.index)
            line.pointed = (.words(index), true)
            lines.append(line)
        }
        return (anchors, lines)
    }

    /// The room between a line and what it opens, under the line (conversation.css `.cv-tools > * + .cv-fold::before`): a run's
    /// steps scroll under it. A step of a run has none of its own.
    /// `holds`: it has a card or a picture of its own (what the page's line opens can be rows after it).
    static func foldAir(_ item: TranscriptItem, page: MacAgentPanePageRow?, holds: Bool) -> CGFloat {
        guard item.kind == .tool else { return 0 }
        return (page.map { $0.toggles && !$0.step } ?? holds) ? 4 : 0
    }

    /// `text` on one line in `font`, at most `width` wide: its whitespace runs (newlines too) one space, as CSS
    /// `white-space: nowrap` draws it, and cut at the tail with an ellipsis where it would overflow.
    static func oneLine(_ text: String, font: CTFont, width: CGFloat) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard lineWidth(flat, font) > width else { return flat }
        let characters = Array(flat)
        var low = 0, high = characters.count
        while low < high {
            let mid = (low + high + 1) / 2
            if lineWidth(String(characters[0..<mid]) + "\u{2026}", font) <= width { low = mid } else { high = mid - 1 }
        }
        return String(characters[0..<low]).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    /// `text`'s width on one line in `font`.
    static func lineWidth(_ text: String, _ font: CTFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]) as CFAttributedString)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}
