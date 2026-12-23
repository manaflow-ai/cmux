import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A row as the page laid it out (``RowFace``): a line with an agent's mark or a name's chip in it, a small card, whatever this
/// presenter has no drawing of its own for. Its words are one string, each piece laid out alone where the page has it, as a table's
/// cells are.
extension MacAgentPanePresenter {
    /// `face` with its top `top` under the block's.
    func faceRow(_ face: RowFace, top: CGFloat, context: BlockLayoutContext) -> LaidBlock {
        let col = column(context.width), spots = face.spots ?? [], families = worn.withLockUnchecked { $0.families }
        var laid = LaidFace()
        var rects: [PlacedRect] = [], icons: [PlacedIcon] = [], builder = DisplayBuilder()
        var words: [(range: NSRange, font: CTFont, box: CGRect, tint: UInt8, over: Int?)] = []
        var apart: [(piece: RowFace.Piece, box: CGRect, tint: UInt8, over: Int?)] = []
        // Pictures draw after everything else, so what the page has over one goes with it.
        var pictures: [PlacedPicture] = []
        var goesOn = false
        for piece in face.at {
            let box = piece.box.offsetBy(dx: col.left, dy: top)
            let on = (piece.on ?? []).filter { $0.count == 2 && spots.indices.contains($0[0]) }
            if let id = piece.img {
                pictures.append(PlacedPicture(src: RichPicture.sent(id), frame: box, radius: CGFloat(piece.round ?? 0), outline: TranscriptPalette.clear, sized: true))
                pictures[pictures.count - 1].fills = piece.fill == true
                continue
            }
            let tint = laid.number(LaidFace.Paint(rest: piece.c, on: Dictionary(on.map { ($0[0], $0[1]) }) { $1 }))
            let over = pictures.lastIndex { $0.frame.intersects(box) }
            if let said = piece.t {
                // What a selection leaves out of words it takes is only drawn.
                if face.select == true, piece.still == true { apart.append((piece, box, tint, over)); continue }
                let font = Self.font(of: piece, in: families), before = builder.utf16Length
                builder.append(piece.gap ?? "", font: font, color: MacColor.text.index)
                let start = builder.utf16Length
                builder.append(Self.shown(said, of: piece, font: font, box, before: col.right), font: font, color: MacColor.text.index, kern: piece.ls.map { CGFloat($0) })
                let end = builder.utf16Length
                words.append((NSRange(location: start, length: end - start), font, box, tint, over))
                if piece.skip == true { goesOn = false; continue }
                if goesOn, let last = laid.searched.last, last.upperBound == before {
                    laid.searched[laid.searched.count - 1] = last.lowerBound..<end
                } else {
                    laid.searched.append(start..<end)
                }
                goesOn = true
            } else if let name = piece.icon {
                let icon = MacPackIcon(name, turned: piece.turned == true ? 90 : 0, row: piece.row == true)
                var placed = PlacedIcon(rect: box, name: icon.atlasName, color: MacColor.text.index)
                placed.tint = tint
                if let over { pictures[over].over.append(.icon(placed)) } else { icons.append(placed) }
            } else if let outline = Self.outline(of: piece) {
                var placed = PlacedIcon(rect: box, outline: outline, color: TranscriptPalette.clear)
                placed.tint = tint
                if let over { pictures[over].over.append(.icon(placed)) } else { icons.append(placed) }
            } else {
                var placed = PlacedRect(rect: box, color: TranscriptPalette.clear, radius: Float(piece.round ?? 0), strokeWidth: Float(piece.line ?? 0),
                                        strokeColor: TranscriptPalette.clear)
                placed.tint = tint
                if let over { pictures[over].over.append(.rect(placed)) } else { rects.append(placed) }
            }
        }
        var glyphs: [PlacedGlyph] = [], lines: [LaidLine] = []
        func put(_ letters: [PlacedGlyph], _ tint: UInt8, _ over: Int?) {
            let letters = Self.tinted(letters, tint)
            if let over { pictures[over].over.append(.glyphs(letters)) } else { glyphs += letters }
        }
        let text = TypesetText(builder, inlineCode: nil)
        for piece in words {
            let line = Self.line(text, piece.range, font: piece.font, in: piece.box, context)
            put(line.glyphs, piece.tint, piece.over)
            lines += line.lines
        }
        for (piece, box, tint, over) in apart {
            var alone = DisplayBuilder()
            let font = Self.font(of: piece, in: families)
            alone.append(Self.shown(piece.t ?? "", of: piece, font: font, box, before: col.right), font: font, color: MacColor.text.index, kern: piece.ls.map { CGFloat($0) })
            let line = Self.line(TypesetText(alone, inlineCode: nil), NSRange(location: 0, length: alone.utf16Length), font: font, in: box, context)
            put(line.glyphs, tint, over)
        }
        let controls = spots.enumerated().map { index, spot in Self.control(spot, index, from: CGPoint(x: col.left, y: top)) }
        let anchors = zip(spots, controls).compactMap { spot, control in
            spot.card == true ? PlacedAnchor(on: .control(control.spot ?? 0), rect: control.rects.dropFirst().reduce(control.rect) { $0.union($1) }) : nil
        }
        return LaidBlock(height: top + CGFloat(face.h), glyphs: glyphs, rects: rects, icons: icons, lines: lines, text: builder.string.string, links: [],
                         linkRanges: [], imageFrame: nil, controls: controls, pictures: pictures, anchors: anchors, face: laid)
    }

    private static func control(_ spot: RowFace.Spot, _ index: Int, from origin: CGPoint) -> PlacedControl {
        let boxes = spot.boxes.map { $0.offsetBy(dx: origin.x, dy: origin.y) }
        var control = PlacedControl(rect: boxes.first ?? .zero, action: spot.press ?? "", label: spot.label ?? "")
        control.others = Array(boxes.dropFirst())
        (control.spot, control.tip, control.isOff) = (index, spot.tip ?? "", spot.off == true)
        return control
    }

    /// The words of `piece` that show: in a column narrower than the page's was, no more than fit in it.
    private static func shown(_ words: String, of piece: RowFace.Piece, font: CTFont, _ box: CGRect, before right: CGFloat) -> String {
        guard let end = piece.cut else { return words }
        let room = max(0, min(box.width, right - box.minX))
        if !end.isEmpty { return oneLine(words, font: font, width: room) }
        // Cut off with nothing in place of the rest: as far as the last letter that begins before the edge.
        let characters = Array(words)
        var low = 0, high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if lineWidth(String(characters[..<(middle - 1)]), font) < room { low = middle } else { high = middle - 1 }
        }
        return String(characters[..<low])
    }

    /// `range` of `text`, which is all in `font`, on its one line in `box`: the box is as tall as the font's letters, or their middles
    /// are one.
    private static func line(_ text: TypesetText, _ range: NSRange, font: CTFont, in box: CGRect, _ context: BlockLayoutContext) -> TextLayout {
        let height = CTFontGetAscent(font).rounded() + CTFontGetDescent(font).rounded()
        return TextLayoutEngine.layout(text, range: range, fonts: context.fonts, left: box.minX, top: box.midY - height / 2, width: 100_000,
                                       lineHeight: .page(height), wrap: false, strut: font)
    }

    private static func tinted(_ glyphs: [PlacedGlyph], _ tint: UInt8) -> [PlacedGlyph] {
        glyphs.map { glyph in
            var glyph = glyph
            glyph.tint = tint
            return glyph
        }
    }

    private static func outline(of piece: RowFace.Piece) -> IconOutline? {
        guard let path = piece.d, let o = piece.o, o.count == 4 else { return nil }
        var outline = IconOutline(path: path, scale: CGSize(width: o[0], height: o[1]), origin: CGPoint(x: o[2], y: o[3]))
        (outline.evenOdd, outline.line, outline.round) = (piece.even == true, CGFloat(piece.line ?? 0), piece.round != nil)
        if let hole = piece.hole, hole.count == 3 { outline.hole = CGRect(x: hole[0] - hole[2], y: hole[1] - hole[2], width: 2 * hole[2], height: 2 * hole[2]) }
        return outline
    }

    /// The font `piece` names as the page's stylesheets do: a size, a weight of 100 to 900, and which of the page's two families.
    private static func font(of piece: RowFace.Piece, in families: [String]) -> CTFont {
        let size = CGFloat(piece.px ?? 13), weight = piece.wt ?? 400
        let font = piece.mono == true ? mono(size, bold: weight >= 600, in: families) : system(size, weight: weight, tabular: piece.tab == true)
        return piece.it == true ? italic(font) : font
    }

    private static func system(_ size: CGFloat, weight: Double, tabular: Bool) -> CTFont {
        #if os(macOS)
        typealias Font = NSFont
        #else
        typealias Font = UIFont
        #endif
        let named: Font.Weight = switch weight {
        case ..<350: .light
        case ..<450: .regular
        case ..<550: .medium
        case ..<650: .semibold
        case ..<750: .bold
        default: .heavy
        }
        return (tabular ? Font.monospacedDigitSystemFont(ofSize: size, weight: named) : Font.systemFont(ofSize: size, weight: named)) as CTFont
    }
}
