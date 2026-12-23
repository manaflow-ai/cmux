import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// What a presenter draws beside a block's words.
struct DrawnPieces {
    var glyphs: [PlacedGlyph] = [], rects: [PlacedRect] = [], icons: [PlacedIcon] = [], controls: [PlacedControl] = []
    var pictures: [PlacedPicture] = []
    /// Those of its controls that the host has a card for under the pointer.
    var cards: [Int] = []
}

extension LaidBlock {
    func with(_ pieces: DrawnPieces) -> LaidBlock {
        with(height: height, under: pieces.rects, glyphs: pieces.glyphs, icons: pieces.icons, controls: pieces.controls, pictures: pieces.pictures,
             anchors: pieces.cards.map { PlacedAnchor(on: .control(controls.count + $0), rect: pieces.controls[$0].rect) })
    }

    func with(_ equations: DrawnEquations) -> LaidBlock {
        with(height: height, under: equations.rects, glyphs: equations.glyphs, icons: equations.icons, equations: equations.laid)
    }
}

/// The boxes among a message's words (``RichPiece``): a reply's picture in a sentence (chips.css `.cv-thumb`), and what a prompt
/// was sent with (UserBubble.tsx, InlinePromptContent.tsx; measured on 768eb1fe, verify react-prompt-pieces.md).
extension MacAgentPanePresenter {
    private enum Piece {
        /// `margin: 2px 4px`.
        static let margin = CGSize(width: 4, height: 2)
        /// A sent picture's corner (`--cv-user-attachment-radius`).
        static let radius: CGFloat = 12
        /// `.acpmux-file-chip`: 32 tall, 8 at its sides, a 16 px icon, 6 between its parts.
        static let chip: CGFloat = 32, side: CGFloat = 8, icon: CGFloat = 16, gap: CGFloat = 6, widest: CGFloat = 340
        /// `.acpmux-paste-chip`: 48 tall, 8 before its mark and 12 after its words, 8 between them; a pick is 240 to 360 wide.
        static let pick: CGFloat = 48, mark: CGFloat = 32, pickEnd: CGFloat = 12, pickLeast: CGFloat = 240, pickMost: CGFloat = 360
        /// `.cv-annotation-chip`, its line too, and its icon.
        static let notes = CGSize(width: 320, height: 32), notesIcon: CGFloat = 14
    }

    /// The fonts of what was sent with a prompt, made once.
    final class PieceFaces: Sendable {
        /// A file's size, 11 px; a pick's rows and its text, 12, 11 and 12 px; the notes' numbers, 13 px; a clip's length, 12 px.
        let size = MacAgentPanePresenter.system(11, bold: false), row = MacAgentPanePresenter.system(12, bold: false)
        let name = MacAgentPanePresenter.system(12, bold: true), text: CTFont
        let notes = MacAgentPanePresenter.system(13, bold: true), time = MacAgentPanePresenter.tabular(12, bold: false)

        init(in families: [String]) { text = MacAgentPanePresenter.mono(12, in: families) }
    }

    /// How large `piece` is in a line `width` wide.
    func pieceBox(_ piece: RichPiece, width: CGFloat, context: BlockLayoutContext) -> InlineRoom.Box {
        if case .thumb = piece { return InlineRoom.Box(pieceSize(piece, most: width, context: context), margin: CGSize(width: 0, height: 6), hangs: true) }
        // `max-width: calc(100% - 8px)`: a narrow bubble's is smaller as a whole.
        return InlineRoom.Box(pieceSize(piece, most: width - 2 * Piece.margin.width, context: context), margin: Piece.margin)
    }

    private func pieceSize(_ piece: RichPiece, most: CGFloat, context: BlockLayoutContext) -> CGSize {
        switch piece {
        case .thumb(let picture): return thumbSize(picture, width: most, context: context)
        case .sent(let picture), .clip(let picture, _):
            let own = picture.size ?? CGSize(width: 160, height: 160), shown = max(1, min(own.width, most))
            return CGSize(width: shown, height: own.height * shown / max(1, own.width))
        case .chip(let chip):
            let name = Self.lineWidth(chip.head, faces.prose.regular) + Self.lineWidth(chip.tail, faces.prose.regular)
            let after = chip.after.map { Piece.gap + Self.lineWidth($0, pieceFaces.size) } ?? 0
            return CGSize(width: max(Piece.chip, min(2 * Piece.side + Piece.icon + Piece.gap + name + after, Piece.widest, most)), height: Piece.chip)
        case .pick(let pick):
            let title = Self.lineWidth(pick.name, pieceFaces.name) + Self.lineWidth(pick.rest, pieceFaces.row), words = max(title, Self.lineWidth(pick.label, pieceFaces.size))
            let width = min(most, Piece.pickMost, max(Piece.pickLeast, 2 * Piece.side + Piece.mark + words + Piece.pickEnd))
            guard let open = pick.open else { return CGSize(width: width, height: Piece.pick) }
            return CGSize(width: width, height: Piece.pick + pickText(open, left: 0, top: 0, width: width, context: context).bottom + 12 + 41)
        case .notes(let label):
            let width = 2 * (1 + Piece.side) + Piece.notesIcon + 4 + Self.lineWidth(label, pieceFaces.notes) + 4
            return CGSize(width: min(width, Piece.notes.width, most), height: Piece.notes.height)
        case .sender(let sender): return CGSize(width: min(senderWidth(sender), most), height: Self.senderLine)
        }
    }

    /// `.acpmux-paste-view__text` in an opened pick `width` wide whose face ends at `top`: 12/18 mono in 12 and 16. The page
    /// scrolls it past 200 px; here all of it shows.
    private func pickText(_ text: String, left: CGFloat, top: CGFloat, width: CGFloat, context: BlockLayoutContext) -> TextLayout {
        var builder = DisplayBuilder()
        builder.append(text, font: pieceFaces.text, color: MacColor.text.index)
        return TextLayoutEngine.layout(builder, fonts: context.fonts, left: left + 16, top: top + 12, width: max(20, width - 32), lineHeight: .page(18))
    }

    // MARK: Rows of them

    /// Where the pieces of `strip` are in a row `width` wide that wraps, from its top left. Over the bubble its lines end at its
    /// right edge, in it they start at the left.
    func stripRows(_ strip: RichStrip, width: CGFloat, context: BlockLayoutContext) -> (rects: [CGRect], size: CGSize) {
        let gap: CGFloat = strip.look == .images ? 8 : 4
        // The room each keeps around it: what had its place among the words has the room it had there.
        let room = strip.look == .placed ? Piece.margin : .zero
        var rects: [CGRect] = [], line = 0..<0, x: CGFloat = 0, y: CGFloat = 0, tall: CGFloat = 0, widest: CGFloat = 0
        func close() {
            for index in line {
                // The line's things stand on its foot, and hang from its top in the row that was placed.
                if strip.look != .placed { rects[index].origin.y += tall - rects[index].height }
                if strip.over { rects[index].origin.x += width - x }
            }
            widest = max(widest, x)
        }
        for (index, piece) in strip.pieces.enumerated() {
            let size = pieceSize(piece, most: width - 2 * room.width, context: context)
            let wide = size.width + 2 * room.width, high = size.height + 2 * room.height
            if index > line.lowerBound, strip.look == .picks || x + gap + wide > width + 0.01 {
                close()
                line = index..<index
                y += tall + gap
                x = 0
                tall = 0
            }
            if index > line.lowerBound { x += gap }
            rects.append(CGRect(x: x, y: y, width: wide, height: high))
            line = line.lowerBound..<(index + 1)
            x += wide
            tall = max(tall, high)
        }
        close()
        return (rects.map { $0.insetBy(dx: room.width, dy: room.height) }, CGSize(width: widest, height: y + tall))
    }

    /// How wide `strip` is with everything in one line, up to `width`.
    func stripWidth(_ strip: RichStrip, width: CGFloat, context: BlockLayoutContext) -> CGFloat {
        let sizes = strip.pieces.map { pieceSize($0, most: width, context: context).width }
        if strip.look == .picks { return sizes.max() ?? 0 }
        return min(width, sizes.reduce(0, +) + CGFloat(max(0, sizes.count - 1)) * (strip.look == .images ? 8 : 4))
    }

    /// `strip` from `top` in `width` from `left`. It has no text.
    func strip(_ strip: RichStrip, top: CGFloat, left: CGFloat, width: CGFloat, context: BlockLayoutContext) -> LaidBlock {
        let rows = stripRows(strip, width: width, context: context)
        var drawn = DrawnPieces()
        for (piece, rect) in zip(strip.pieces, rows.rects) { draw(piece, in: rect.offsetBy(dx: left, dy: top), context: context, into: &drawn) }
        return Self.empty.with(height: top + rows.size.height).with(drawn)
    }

    func draw(_ piece: RichPiece, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        switch piece {
        case .thumb(let picture):
            thumb(picture, in: rect, sized: Self.size(picture, share: rect.width, alone: true, context: context).sized, context: context, into: &drawn)
        case .sent(let picture): sent(picture, in: rect, context: context, into: &drawn)
        case .clip(let picture, let time): clip(picture, time, in: rect, context: context, into: &drawn)
        case .chip(let chip): self.chip(chip, in: rect, context: context, into: &drawn)
        case .pick(let pick): self.pick(pick, in: rect, context: context, into: &drawn)
        case .notes(let label): notes(label, in: rect, context: context, into: &drawn)
        case .sender(let sender): self.sender(sender, in: rect, context: context, into: &drawn)
        }
    }

    // MARK: Each of them

    /// `text` on one line `line` tall from (`left`, `top`), cut to `width`.
    private func put(_ text: String, _ font: CTFont, _ ink: MacColor, left: CGFloat, top: CGFloat, width: CGFloat, line: CGFloat, context: BlockLayoutContext,
                     into drawn: inout DrawnPieces) {
        guard width > 0, !text.isEmpty else { return }
        drawn.glyphs += ellipsized(text, font: font, color: ink.index, left: left, top: top, width: width + 0.5, line: line, context: context).glyphs
    }

    /// `SentImage`: on a plate of its own until it is here and where it is clear; one that cannot be read is a dashed frame that
    /// says so.
    private func sent(_ picture: RichPicture, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        guard picture.state != .load else { return failed(picture, in: rect, context: context, into: &drawn) }
        drawn.rects.append(PlacedRect(rect: rect, color: MacColor.pieceBack.index, radius: Float(Piece.radius)))
        if picture.state == .shown {
            drawn.pictures.append(PlacedPicture(src: picture.src, frame: rect, radius: Piece.radius, outline: MacColor.pieceOutline.index, sized: true))
        }
        // `.cv-user__sourced > .acpmux-source-badge`.
        badge(picture.badge, in: CGRect(x: rect.maxX - 22, y: rect.minY + 6, width: 16, height: 16), into: &drawn)
        if let press = picture.press {
            drawn.controls.append(PlacedControl(rect: rect, action: press, label: picture.alt.isEmpty ? "Image" : picture.alt, radius: Float(Piece.radius)))
        }
    }

    /// The icon of the app an attachment came from (`SourceBadge.tsx`).
    private func badge(_ badge: RichBadge?, in rect: CGRect, into drawn: inout DrawnPieces) {
        guard let badge else { return }
        drawn.pictures.append(PlacedPicture(src: badge.src, frame: rect, radius: 0, outline: TranscriptPalette.clear, sized: true))
    }

    private func failed(_ picture: RichPicture, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        drawn.rects.append(PlacedRect(rect: rect, color: MacColor.card.index, radius: Float(Piece.radius), strokeWidth: 1, strokeColor: MacColor.controlLine.index))
        let font = faces.captions.regular, inner = rect.insetBy(dx: 12, dy: 0), button = picture.press == nil ? nil : picture.word
        var top = rect.midY - (16 + 4 + 15 + (button == nil ? 0 : 4 + 22)) / 2
        drawn.icons.append(PlacedIcon(rect: CGRect(x: rect.midX - 8, y: top, width: 16, height: 16), name: MacAgentPaneMarks.icon("site.permission.images"), color: MacColor.muted.index))
        top += 20
        let words = min(inner.width, Self.lineWidth(picture.alt, font))
        put(picture.alt, font, .muted, left: rect.midX - words / 2, top: top, width: words, line: 15, context: context, into: &drawn)
        guard let button, let press = picture.press else { return }
        let width = min(inner.width, Self.lineWidth(button, font))
        put(button, font, .text, left: rect.midX - width / 2, top: top + 15 + 4 + 3.5, width: width, line: 15, context: context, into: &drawn)
        let box = CGRect(x: rect.midX - width / 2 - 8, y: top + 19, width: width + 16, height: 22)
        drawn.rects.append(PlacedRect(rect: box, color: TranscriptPalette.clear, radius: 6, strokeWidth: 1, strokeColor: MacColor.controlLine.index))
        drawn.controls.append(PlacedControl(rect: box, action: press, label: button, radius: 6))
    }

    /// `SentVideoTile.tsx`: its still, cut to fill the tile, a round play mark in its middle and its length at its corner, where
    /// that is clear of the mark.
    private func clip(_ picture: RichPicture, _ time: String?, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        drawn.rects.append(PlacedRect(rect: rect, color: MacColor.pieceBack.index, radius: Float(Piece.radius)))
        var placed = PlacedPicture(src: picture.src, frame: rect, radius: Piece.radius, outline: MacColor.pieceOutline.index, sized: true)
        placed.fills = true
        let play = min(32, max(20, rect.height * 0.4)), mark = CGRect(x: rect.midX - play / 2, y: rect.midY - play / 2, width: play, height: play)
        if let word = picture.word {
            // Nothing here plays it: it says so over the whole tile (`.cv-user__video-unplayable`).
            let width = min(rect.width - 16, Self.lineWidth(word, pieceFaces.row))
            placed.over = [.rect(PlacedRect(rect: rect, color: MacColor.scrim.index, radius: Float(Piece.radius))),
                           .glyphs(ellipsized(word, font: pieceFaces.row, color: MacColor.scrimInk.index, left: rect.midX - width / 2, top: rect.midY - 7.5, width: width + 0.5,
                                              line: 15, context: context).glyphs)]
        } else {
            placed.over = [.rect(PlacedRect(rect: mark, color: MacColor.bubble.index, radius: Float(play / 2))),
                       .icon(PlacedIcon(rect: CGRect(x: rect.midX - 7, y: rect.midY - 8, width: 16, height: 16), name: MacPackIcon("media.play", solid: true).atlasName, color: MacColor.text.index))]
        }
        if let time, !time.isEmpty {
            let width = Self.lineWidth(time, pieceFaces.time) + 8, label = CGRect(x: rect.maxX - 6 - width, y: rect.maxY - 6 - 16.8, width: width, height: 16.8)
            if !label.intersects(mark), label.minX >= rect.minX {
                placed.over.append(.rect(PlacedRect(rect: label, color: MacColor.scrim.index, radius: 4)))
                placed.over.append(.glyphs(ellipsized(time, font: pieceFaces.time, color: MacColor.scrimInk.index, left: label.minX + 4, top: label.minY, width: width,
                                                      line: 16.8, context: context).glyphs))
            }
        }
        drawn.pictures.append(placed)
        badge(picture.badge, in: CGRect(x: rect.maxX - 22, y: rect.minY + 6, width: 16, height: 16), into: &drawn)
        guard let press = picture.press else { return }
        drawn.controls.append(PlacedControl(rect: rect, action: press, label: picture.alt.isEmpty ? "Video" : picture.alt, radius: Float(Piece.radius)))
    }

    /// The plate of a file or a pick.
    private func plate(_ rect: CGRect, radius: Float, into drawn: inout DrawnPieces) {
        drawn.rects.append(PlacedRect(rect: rect, color: MacColor.chipFill.index, radius: radius, strokeWidth: 0.5, strokeColor: MacColor.chipLine.index))
    }

    /// `FileAttachment.tsx`: the name's start gives way, its end and the size never do, and stay at the chip's end.
    private func chip(_ chip: RichChip, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        plate(rect, radius: 6, into: &drawn)
        drawn.icons.append(PlacedIcon(rect: CGRect(x: rect.minX + Piece.side, y: rect.midY - Piece.icon / 2, width: Piece.icon, height: Piece.icon),
                                      name: chip.icon, color: MacColor.softInk.index))
        let name = faces.prose.regular, line = faces.prose.line, top = rect.midY - line / 2, left = rect.minX + Piece.side + Piece.icon + Piece.gap
        let after = chip.after.map { Self.lineWidth($0, pieceFaces.size) } ?? 0, tail = Self.lineWidth(chip.tail, name)
        let room = rect.maxX - Piece.side - left - tail - (after > 0 ? after + Piece.gap : 0), head = max(0, min(room, Self.lineWidth(chip.head, name)))
        put(chip.head, name, .text, left: left, top: top, width: head, line: line, context: context, into: &drawn)
        put(chip.tail, name, .text, left: left + head, top: top, width: tail, line: line, context: context, into: &drawn)
        put(chip.after ?? "", pieceFaces.size, .softInk, left: left + head + tail + Piece.gap, top: top, width: after, line: line, context: context, into: &drawn)
        // `.acpmux-file-chip > .acpmux-source-badge`: over its icon's top right corner.
        badge(chip.badge, in: CGRect(x: rect.minX + 17, y: rect.minY + 4, width: 12, height: 12), into: &drawn)
        guard let press = chip.press else { return }
        drawn.controls.append(PlacedControl(rect: rect, action: press, label: chip.head + chip.tail, radius: 6, hover: MacColor.pieceHover.index,
                                            pressed: MacColor.pieceHover.index))
    }

    /// `ContentChip.tsx` of a pick: its mark, the element and a snippet over what it is; opened, its report and Collapse under that.
    private func pick(_ pick: RichPick, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        plate(rect, radius: 8, into: &drawn)
        let mark = CGRect(x: rect.minX + Piece.side, y: rect.minY + 8, width: Piece.mark, height: Piece.mark)
        let icon = CGRect(x: mark.midX - 8, y: mark.midY - 8, width: 16, height: 16)
        drawn.rects.append(PlacedRect(rect: mark, color: MacColor.pieceBack.index, radius: 9))
        if let number = pick.number {
            drawn.rects.append(PlacedRect(rect: icon, color: MacColor.text.index, radius: 8))
            let width = Self.lineWidth(number, pieceFaces.size)
            put(number, pieceFaces.size, .pageInk, left: icon.midX - width / 2, top: icon.minY, width: width, line: 16, context: context, into: &drawn)
        } else if let name = pick.icon {
            drawn.icons.append(PlacedIcon(rect: icon, name: name, color: MacColor.softInk.index))
        }
        let left = mark.maxX + Piece.side, end = rect.maxX - Piece.pickEnd, name = min(end - left, Self.lineWidth(pick.name, pieceFaces.name))
        put(pick.name, pieceFaces.name, .text, left: left, top: rect.minY + 9, width: name, line: 16, context: context, into: &drawn)
        // What has no room is not cut but left out.
        let rest = Self.lineWidth(pick.rest, pieceFaces.row)
        if left + name + rest <= end + 0.5 { put(pick.rest, pieceFaces.row, .strongInk, left: left + name, top: rect.minY + 9, width: rest, line: 16, context: context, into: &drawn) }
        put(pick.label, pieceFaces.size, .softInk, left: left, top: rect.minY + 25, width: end - left, line: 14, context: context, into: &drawn)
        let face = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: Piece.pick)
        if let press = pick.press {
            drawn.controls.append(PlacedControl(rect: face, action: press, label: [pick.name + pick.rest, pick.label].filter { !$0.isEmpty }.joined(separator: ", "), radius: 8))
        }
        guard let open = pick.open else { return }
        let text = pickText(open, left: rect.minX, top: face.maxY, width: rect.width, context: context), foot = text.bottom + 12
        drawn.glyphs += text.glyphs
        for y in [face.maxY, foot] { drawn.rects.append(PlacedRect(rect: CGRect(x: rect.minX, y: y, width: rect.width, height: 1), color: MacColor.chipLine.index)) }
        // `.acpmux-chip-collapse`: 24 tall, 8 at its sides, a 12 px chevron 4 before the word.
        let word = Self.lineWidth(pick.less, pieceFaces.row), button = CGRect(x: rect.maxX - 8 - (word + 32), y: foot + 9, width: word + 32, height: 24)
        drawn.icons.append(PlacedIcon(rect: CGRect(x: button.minX + 8, y: button.minY + 6, width: 12, height: 12), name: "chevron.up", color: MacColor.softInk.index))
        put(pick.less, pieceFaces.row, .softInk, left: button.minX + 24, top: button.minY + 4, width: word, line: 16, context: context, into: &drawn)
        if let press = pick.press {
            drawn.controls.append(PlacedControl(rect: button, action: press, label: pick.less, radius: 6, hover: MacColor.pieceHover.index, pressed: MacColor.pieceHover.index))
        }
    }

    /// `AnnotationChip.tsx`, read only: a 14 px mark and the notes' numbers.
    private func notes(_ label: String, in rect: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        drawn.rects.append(PlacedRect(rect: rect, color: MacColor.notesFill.index, radius: 12, strokeWidth: 1, strokeColor: MacColor.pieceBack.index))
        let left = rect.minX + 1 + Piece.side
        drawn.icons.append(PlacedIcon(rect: CGRect(x: left, y: rect.midY - Piece.notesIcon / 2, width: Piece.notesIcon, height: Piece.notesIcon),
                                      name: MacAgentPaneMarks.icon("agent.chat"), color: MacColor.muted.index))
        let words = left + Piece.notesIcon + 4
        put(label, pieceFaces.notes, .text, left: words, top: rect.minY + 5, width: rect.maxX - 1 - Piece.side - 4 - words, line: 22, context: context, into: &drawn)
    }
}
