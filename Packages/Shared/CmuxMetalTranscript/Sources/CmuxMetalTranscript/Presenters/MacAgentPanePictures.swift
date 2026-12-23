import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// A reply's pictures (Markdown.tsx `Thumbs`, ReplyImage.tsx, chips.css `.cv-thumb`): one alone, or a row in which each has the
/// same share of the width, its caption under it. One that shows takes its own shape; until its size is known, and in every
/// other state, it is a frame of 16 by 10.
extension MacAgentPanePresenter {
    private enum Thumb {
        static let gap: CGFloat = 8, least: CGFloat = 140, widestRow: CGFloat = 968, widest: CGFloat = 480, tallest: CGFloat = 360
        static let over: CGFloat = 6, caption: CGFloat = 16, captionGap: CGFloat = 4
    }

    /// Where picture `index` of `count` goes: its row, its left edge in the column, and its share of the width.
    private static func share(_ index: Int, of count: Int, width: CGFloat) -> (row: Int, x: CGFloat, width: CGFloat) {
        guard count > 1 else { return (0, 0, width) }
        let room = min(width, Thumb.widestRow), columns = max(1, min(count, Int((room + Thumb.gap) / (Thumb.least + Thumb.gap))))
        let each = (room - Thumb.gap * CGFloat(columns - 1)) / CGFloat(columns)
        return (index / columns, CGFloat(index % columns) * (each + Thumb.gap), each)
    }

    /// How large `picture` draws in `share` points, and whether that is its own shape.
    static func size(_ picture: RichPicture, share: CGFloat, alone: Bool, context: BlockLayoutContext) -> (size: CGSize, sized: Bool) {
        if picture.state == .shown, let own = context.pictures[picture.src] ?? picture.size, own.width > 0, own.height > 0 {
            let width = min(share, own.width, Thumb.tallest * own.width / own.height)
            return (CGSize(width: width, height: width * own.height / own.width), true)
        }
        let width = alone ? min(share, Thumb.widest) : share
        return (CGSize(width: width, height: width * 10 / 16), false)
    }

    /// The height of `pictures` in `width` points, their margins too, and the top and height of each of their rows.
    func picturesHeight(_ pictures: [RichPicture], width: CGFloat, context: BlockLayoutContext) -> (height: CGFloat, rows: [(top: CGFloat, height: CGFloat)]) {
        var heights: [CGFloat] = []
        for (index, picture) in pictures.enumerated() {
            let place = Self.share(index, of: pictures.count, width: width)
            var height = Self.size(picture, share: place.width, alone: pictures.count == 1, context: context).size.height
            // Alone its margins are its own, over its caption; in a row they are the row's.
            if pictures.count == 1 { height += 2 * Thumb.over }
            if picture.caption != nil { height += Thumb.captionGap + Thumb.caption }
            if place.row < heights.count { heights[place.row] = max(heights[place.row], height) } else { heights.append(height) }
        }
        var top = pictures.count > 1 ? Thumb.over : 0, rows: [(top: CGFloat, height: CGFloat)] = []
        for height in heights { rows.append((top: top, height: height)); top += height + Thumb.gap }
        return (max(0, top - Thumb.gap) + (pictures.count > 1 ? Thumb.over : 0), rows)
    }

    func richPictures(_ pictures: [RichPicture], y: CGFloat, left: CGFloat, width: CGFloat, context: BlockLayoutContext) -> LaidBlock {
        let alone = pictures.count == 1, plan = picturesHeight(pictures, width: width, context: context)
        var drawn = DrawnPieces(), lines: [LaidLine] = []
        var captions = DisplayBuilder(), ranges: [NSRange?] = []
        for picture in pictures {
            guard let caption = picture.caption else { ranges.append(nil); continue }
            if captions.utf16Length > 0 { captions.append("\n", font: faces.captions.regular, color: MacColor.muted.index) }
            let from = captions.utf16Length
            captions.append(caption, font: faces.captions.regular, color: MacColor.muted.index)
            ranges.append(NSRange(location: from, length: captions.utf16Length - from))
        }
        let words = TypesetText(captions, inlineCode: nil)
        for (index, picture) in pictures.enumerated() {
            let place = Self.share(index, of: pictures.count, width: width), top = y + plan.rows[place.row].top + (alone ? Thumb.over : 0)
            let (size, sized) = Self.size(picture, share: place.width, alone: alone, context: context)
            let x = left + place.x + (alone ? 0 : (place.width - size.width) / 2)
            let frame = CGRect(x: x, y: top, width: size.width, height: size.height)
            thumb(picture, in: frame, sized: sized, context: context, into: &drawn)
            guard let range = ranges[index], let caption = picture.caption else { continue }
            let under = frame.maxY + (alone ? Thumb.over : 0) + Thumb.captionGap, room = Self.lineWidth(caption, faces.captions.regular)
            if room <= place.width {
                let laid = TextLayoutEngine.layout(words, range: range, fonts: context.fonts, left: left + place.x + (place.width - room) / 2, top: under,
                                                   width: room + 1, lineHeight: .page(Thumb.caption), wrap: false)
                drawn.glyphs += laid.glyphs
                lines += laid.lines
            } else {
                // Cut to its share, it draws other words than it holds: no line a selection could go by.
                drawn.glyphs += ellipsized(caption, font: faces.captions.regular, color: MacColor.muted.index, left: left + place.x, top: under, width: place.width,
                                     line: Thumb.caption, context: context).glyphs
            }
        }
        return LaidBlock(height: y + plan.height, glyphs: [], rects: [], lines: lines, text: captions.string.string, links: [], linkRanges: [],
                         imageFrame: nil).with(drawn)
    }

    /// How large `picture`, in the middle of a line `width` wide, draws there: as one alone in its paragraph.
    func thumbSize(_ picture: RichPicture, width: CGFloat, context: BlockLayoutContext) -> CGSize {
        Self.size(picture, share: width, alone: true, context: context).size
    }

    /// `sized`: `frame` has the picture's own shape.
    func thumb(_ picture: RichPicture, in frame: CGRect, sized: Bool, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        if picture.state == .shown {
            drawn.pictures.append(PlacedPicture(src: picture.src, frame: frame, radius: 8, outline: MacColor.mediaOutline.index, sized: sized))
        }
        if sized {
            drawn.controls.append(Self.opener(picture, in: frame, radius: 10))
        } else {
            drawn.rects.append(PlacedRect(rect: frame, color: MacColor.card.index, radius: 10, strokeWidth: 1, strokeColor: MacColor.cardRing.index))
            self.frame(picture, in: frame, context: context, into: &drawn)
        }
    }

    /// Opens `picture` where it draws.
    private static func opener(_ picture: RichPicture, in frame: CGRect, radius: Float) -> PlacedControl {
        PlacedControl(rect: frame, action: picture.press ?? "picture:\(picture.src)", label: picture.alt.isEmpty ? "Image" : picture.alt, radius: radius)
    }

    /// What a call returned or wrote, at the end of its closed line (ToolVisualPreview.tsx `.cv-tool-visual`): the picture covers its
    /// 34 x 24 chip (`object-fit: cover`), not inset by its ring (verify 9fd0e4ac chip-zoom); its corners are the loaded picture's own
    /// `--cv-media-radius` 8, inside the chip's 4, its 1 px outline over it (`mediaOutline`). One that does not show has its frame and an icon.
    func chip(_ picture: RichPicture, right: CGFloat, top: CGFloat, into drawn: inout DrawnPieces) {
        let frame = CGRect(x: right - 34, y: top + 4, width: 34, height: 24)
        switch picture.state {
        case .gone: return
        case .shown:
            var placed = PlacedPicture(src: picture.src, frame: frame, radius: 8, outline: MacColor.mediaOutline.index, sized: true)
            placed.fills = true
            drawn.pictures.append(placed)
            // The page shows it larger under the pointer (`.cv-tool-visual-card`).
            drawn.cards.append(drawn.controls.count)
            drawn.controls.append(Self.opener(picture, in: frame, radius: 4))
        case .waiting, .card, .load:
            drawn.rects.append(PlacedRect(rect: frame, color: MacColor.card.index, radius: 4, strokeWidth: 1, strokeColor: MacColor.cardRing.index))
            drawn.icons.append(PlacedIcon(rect: CGRect(x: frame.midX - 8, y: frame.midY - 8, width: 16, height: 16),
                                          name: MacAgentPaneMarks.icon("site.permission.images"), color: MacColor.muted.index))
        }
    }

    /// The same once the line is open (ToolRow.tsx `ToolImages`), all of them in rows from `top`: each its own size, but no wider than 320
    /// and no taller than a reply's. Where they end.
    func shots(_ pictures: [RichPicture], top: CGFloat, left: CGFloat, width: CGFloat, context: BlockLayoutContext, into drawn: inout DrawnPieces) -> CGFloat {
        var at = CGPoint(x: left, y: top), end = top
        for picture in pictures where picture.state != .gone {
            let (size, sized) = Self.size(picture, share: min(width, 320), alone: false, context: context)
            if at.x > left, at.x + size.width > left + width + 0.01 { at = CGPoint(x: left, y: end + Thumb.gap) }
            thumb(picture, in: CGRect(origin: at, size: size), sized: sized, context: context, into: &drawn)
            at.x += size.width + Thumb.gap
            end = max(end, at.y + size.height)
        }
        return end
    }

    /// About how tall they are, with the room over and under them.
    func shotsHeight(_ pictures: [RichPicture], width: CGFloat, context: BlockLayoutContext) -> Double {
        var drawn = DrawnPieces()
        return pictures.isEmpty ? 0 : 12 + Double(shots(pictures, top: 0, left: 0, width: width, context: context, into: &drawn))
    }

    /// `line`, which its page laid out from `top`, with its call's pictures. `air`: what the line has under it before anything it opens.
    func pictured(_ line: LaidBlock, _ item: TranscriptItem, top: CGFloat, air: CGFloat, col: Column, context: BlockLayoutContext) -> LaidBlock {
        guard !item.pictures.isEmpty else { return line }
        var drawn = DrawnPieces(), height = line.height
        if opened(item) {
            height = shots(item.pictures, top: height + air + 4, left: col.proseLeft, width: col.proseWidth, context: context, into: &drawn) + 8
        } else if let first = item.pictures.first {
            chip(first, right: col.right, top: top, into: &drawn)
        }
        return line.with(drawn).with(height: height)
    }

    /// What a frame says in its middle: an icon, then a waiting picture's name under it, or beside it what the picture is and the
    /// button that opens or loads it.
    private func frame(_ picture: RichPicture, in frame: CGRect, context: BlockLayoutContext, into drawn: inout DrawnPieces) {
        let name = [picture.name, picture.alt].compactMap(\.self).first { !$0.isEmpty } ?? (picture.src.hasPrefix("data:") || RichPicture.sentID(picture.src) != nil ? "" : (picture.src as NSString).lastPathComponent)
        func words(_ text: String, _ font: CTFont, _ ink: MacColor, _ x: CGFloat, _ top: CGFloat, _ width: CGFloat) {
            drawn.glyphs += ellipsized(text, font: font, color: ink.index, left: x, top: top, width: width, line: Thumb.caption, context: context).glyphs
        }
        func icon(_ size: CGFloat, _ x: CGFloat, _ top: CGFloat) {
            drawn.icons.append(PlacedIcon(rect: CGRect(x: x, y: top, width: size, height: size), name: MacAgentPaneMarks.icon("site.permission.images"), color: MacColor.muted.index))
        }
        let inner = frame.insetBy(dx: 4, dy: 4)
        guard picture.state == .card || picture.state == .load else {
            let width = min(inner.width, ceil(Self.lineWidth(name, faces.captions.regular))), top = frame.midY - (20 + 6 + Thumb.caption) / 2
            icon(20, frame.midX - 10, top)
            return words(name, faces.captions.regular, .muted, frame.midX - width / 2, top + 26, width)
        }
        // One line in the middle, 8 apart, the name giving up room first.
        let button = picture.press == nil ? nil : picture.word ?? "Open"
        let buttonWidth = button.map { ceil(Self.lineWidth($0, faces.captions.regular)) + 18 } ?? 0, note = picture.note ?? ""
        let noteWidth = note.isEmpty ? 0 : ceil(Self.lineWidth(note, faces.captions.regular))
        let rest = 16 + 8 + (noteWidth > 0 ? noteWidth + 8 : 0) + (buttonWidth > 0 ? buttonWidth + 8 : 0)
        let nameFont = picture.state == .card ? faces.captions.bold : faces.captions.regular
        let nameWidth = max(0, min(inner.width - 16 - rest, ceil(Self.lineWidth(name, nameFont))))
        var x = frame.midX - (rest + nameWidth) / 2
        icon(16, x, frame.midY - 8)
        x += 24
        words(name, nameFont, .muted, x, frame.midY - 8, nameWidth)
        x += nameWidth + 8
        if noteWidth > 0 { words(note, faces.captions.regular, .link, x, frame.midY - 8, noteWidth); x += noteWidth + 8 }
        guard let button, let press = picture.press else { return }
        let box = CGRect(x: x, y: frame.midY - 11, width: buttonWidth, height: 22)
        drawn.rects.append(PlacedRect(rect: box, color: TranscriptPalette.clear, radius: 6, strokeWidth: 1, strokeColor: MacColor.controlLine.index))
        words(button, faces.captions.regular, .text, box.minX + 9, frame.midY - 8, buttonWidth)
        drawn.controls.append(PlacedControl(rect: box, action: press, label: "\(button) \(name)", radius: 6))
    }
}
