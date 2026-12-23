import CoreGraphics
import CoreText
import Foundation

/// Where what stands beside a reply's words goes, by the page's own rules (webviews `annotations/markerLayout.ts`,
/// `markerClearance.ts` and `AnnotationOverlay.tsx`): boxes and places in the viewport's points.
public enum NotePlaces {
    /// A mark's side, and half of it.
    public static let mark: CGFloat = 25, half: CGFloat = 12.5
    /// From one mark to the next when they would touch, and the farthest one stands from the end of its words.
    static let step: CGFloat = 27, farthest: CGFloat = 24
    /// Between the words and the button over them, which also keeps that far from the sides; and the room it needs there.
    static let gap: CGFloat = 8, buttonRoom: CGFloat = 36
    /// A preview: over its mark this far, never nearer to an edge than that, and no wider.
    static let previewGap: CGFloat = 12, edge: CGFloat = 16
    public static let previewWidest: CGFloat = 294

    /// Where the mark of `words` (a box a line) stands, by its middle. `end`: the x its words end at; `limit`: the most x it may have.
    /// At home it rises out of its line into the one over that. With words there, it stands after its own words when their line ends
    /// with them, else as far down as clears the line over it.
    public static func spot(_ lines: [CGRect], words: [CGRect], end: CGFloat, limit: CGFloat) -> CGPoint {
        guard let own = words.min(by: { $0.minY < $1.minY }) else { return .zero }
        let top = own.minY, home = CGPoint(x: end, y: top - half)
        let above = lines.filter { $0.minY < top - 4 && $0.maxY > top - mark + 1 && $0.minX < end + half && $0.maxX > end - half }
        guard let foot = above.map(\.maxY).max() else { return home }
        let level = lines.filter { abs($0.minY - top) < 4 }
        let right = level.filter { $0.maxY > top }.map(\.maxX).reduce(end, max), beside = right + 2 + half
        let clear = !level.contains { $0.minX < beside + half && $0.maxX > beside - half && $0.maxX > end }
        if clear, beside - end <= farthest, beside <= limit { return CGPoint(x: beside, y: own.midY) }
        return CGPoint(x: end, y: home.y + min(half, foot - (top - mark)))
    }

    /// Marks that would touch, side by side: in reading order, each a step right of the one it would cover, none past `width`.
    public static func spread(_ marks: [CGPoint], width: CGFloat) -> [CGPoint] {
        var marks = marks
        let order = marks.indices.sorted { (marks[$0].y, marks[$0].x) < (marks[$1].y, marks[$1].x) }
        for (at, index) in order.enumerated() {
            for before in order[..<at] where abs(marks[before].y - marks[index].y) < mark && abs(marks[before].x - marks[index].x) < step {
                marks[index].x = marks[before].x + step
            }
            marks[index].x = min(width - half, marks[index].x)
        }
        return marks
    }

    /// Where the preview of the mark at `mark` stands: `size` large, over its middle; under it when the view's top is too near.
    public static func preview(_ mark: CGPoint, size: CGSize, width: CGFloat) -> CGPoint {
        let above = mark.y - half - previewGap - size.height
        return CGPoint(x: max(edge, min(width - edge - size.width, mark.x - size.width / 2)), y: above >= edge ? above : mark.y + half + previewGap)
    }

    /// Whether the button for words with the box `words` stands under them: the view's top has no room for it over them.
    public static func isUnder(_ words: CGRect) -> Bool { words.minY - gap - buttonRoom < 0 }

    /// Where that button stands.
    public static func button(_ words: CGRect, size: CGSize, width: CGFloat, under: Bool) -> CGPoint {
        CGPoint(x: max(gap, min(width - gap - size.width, words.midX - size.width / 2)), y: under ? words.maxY + gap : words.minY - gap - size.height)
    }
}

/// Something the transcript draws over words: for their comments, or as the pointer rests.
public enum NotePart: Equatable, Sendable {
    /// The button on words just selected, with its words.
    case button(String, hovered: Bool)
    /// A comment's mark. `grown`: how far it has grown under the pointer, 0 to 1.
    case mark(String, grown: CGFloat)
    /// What a comment says.
    case preview(String)
    /// A tooltip (``TipBoard``).
    case tip(String)
}

/// One of those as it is drawn: from its own top left, over everything else.
public struct NoteCard {
    public var size: CGSize
    public var rects: [PlacedRect], glyphs: [PlacedGlyph]
    /// Under it, the last one over the others.
    public var shadows: [Shadow]
    /// It is a layer of its own in the page, which stands on whole pixels.
    public var isLayer: Bool

    /// The shadow of a box `spread` larger than the card all round (CSS `box-shadow`), with corners of `radius`.
    public struct Shadow {
        public var down: CGFloat, blur: CGFloat, spread: CGFloat, radius: CGFloat, color: ColorIndex

        public init(down: CGFloat, blur: CGFloat, spread: CGFloat = 0, radius: CGFloat, color: ColorIndex) {
            self.down = down; self.blur = blur; self.spread = spread; self.radius = radius; self.color = color
        }
    }

    public init(size: CGSize, rects: [PlacedRect], glyphs: [PlacedGlyph], shadows: [Shadow] = [], isLayer: Bool = false) {
        self.size = size; self.rects = rects; self.glyphs = glyphs; self.shadows = shadows; self.isLayer = isLayer
    }
}

/// Where a comment's words are on screen, as a browser has them (`Range.getClientRects`): a box for each line of the first block and
/// the last, as tall as its letters' font, and one for all of each block between.
public struct NotedPlace: Equatable, Sendable {
    public var words: [CGRect]
    /// The lines of words near them, theirs too.
    public var lines: [CGRect]
    public var box: CGRect { words.dropFirst().reduce(words.first ?? .zero) { $0.union($1) } }

    /// Where the mark goes in a view `width` wide, before others are looked at.
    public func mark(width: CGFloat) -> CGPoint {
        let limit = width - NotePlaces.half
        return NotePlaces.spot(lines, words: words, end: min(limit, words.map(\.maxX).max() ?? limit), limit: limit)
    }
}

extension TranscriptViewport {
    /// Where `selection`, in one item, is among the blocks drawn last, `screen`; nil when none of it is there.
    public func place(of selection: TranscriptSelection, on screen: [VisibleBlock]) -> NotedPlace? {
        let from = selection.lower, to = selection.upper
        guard !selection.isEmpty, to.block < document.blockCount, let first = screen.first?.index, let last = screen.last?.index,
              from.block <= last, to.block >= first else { return nil }
        var words: [CGRect] = []
        // Its ends, and between them what is on screen; else one block for all of those.
        let between = (from.block + 1)..<max(from.block + 1, to.block), seen = between.clamped(to: first..<(last + 1))
        let ends = from.block == to.block ? [from.block] : [from.block] + (seen.isEmpty ? Array(between.prefix(1)) : Array(seen)) + [to.block]
        for index in ends {
            // Of what is far off screen only its place is known, which is enough for what stands beside its ends.
            guard index == from.block || index == to.block, let laid = document.cachedBlock(index) else {
                let box = box(ofBlock: index, screen)
                if box.height > 0 { words.append(box) }
                continue
            }
            guard let (start, end) = selection.range(in: index, length: (laid.text as NSString).length), start < end else { continue }
            words += rects(start..<end, of: laid, at: index, screen)
        }
        guard let top = words.map(\.minY).min(), let bottom = words.map(\.maxY).max() else { return nil }
        // Beside its first line stands the mark, over it or under its last one the editor.
        let near = screen.filter { $0.index <= to.block + 1 && CGFloat($0.y) < bottom + 130 && CGFloat($0.y) + $0.block.height > top - 130 }
            .flatMap { rects(0..<($0.block.text as NSString).length, of: $0.block, at: $0.index, screen) }
        return NotedPlace(words: words, lines: near)
    }

    /// The lines of words `range` of a block, on screen. A blank one is none.
    private func rects(_ range: Range<Int>, of laid: LaidBlock, at index: Int, _ screen: [VisibleBlock]) -> [CGRect] {
        let visible = screen.first { $0.index == index }
        let top = visible.map { CGFloat($0.y) } ?? CGFloat(document.top(of: index) - offset), aside = visible?.sideways?.offset ?? 0
        return laid.markRects(range).map { $0.offsetBy(dx: -aside, dy: top) }
    }

    /// The box of all of a block: the column from where its words start, without the room over it and under it.
    private func box(ofBlock index: Int, _ screen: [VisibleBlock]) -> CGRect {
        let reach = document.presenter.reach(width: document.context.width), block = document.blocks[index]
        let leaf = document.items[Int(block.item)].leaf(of: block)
        let top = screen.first { $0.index == index }.map { CGFloat($0.y) } ?? CGFloat(document.top(of: index) - offset)
        let height = CGFloat((index + 1 < document.blockCount ? document.top(of: index + 1) : document.totalHeight) - document.top(of: index))
        let left = reach.lowerBound + (leaf?.left ?? 0), above = leaf?.above ?? 0
        return CGRect(x: left, y: top + above, width: max(0, reach.upperBound - left), height: max(0, height - above - (leaf?.tail ?? 0)))
    }
}
