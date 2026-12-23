import CoreGraphics
import CoreText
import Foundation

/// TeX in a message. `block`: on a line of its own.
public struct Equation: Hashable, Sendable {
    public var tex: String, block: Bool
    public init(_ tex: String, block: Bool = false) { self.tex = tex; self.block = block }
    /// What a copy writes of it.
    public var source: String { block ? "$$\(tex)$$" : "$\(tex)$" }
}

/// An equation as its page typeset it. Every length is a part of the size of the text it stands in: x from its left edge, y down
/// from its baseline.
public final class EquationLayout: Sendable {
    /// What it draws. A colour of `nil` is the text's own.
    public struct Ink: Sendable {
        /// Characters of one font at one size, on one baseline.
        public struct Words: Sendable {
            public var font: CTFont, size: CGFloat, y: CGFloat
            public var glyphs: [(glyph: CGGlyph, x: CGFloat)]
            public var color: RGBA?
            public init(font: CTFont, size: CGFloat, y: CGFloat, glyphs: [(glyph: CGGlyph, x: CGFloat)], color: RGBA?) {
                self.font = font; self.size = size; self.y = y; self.glyphs = glyphs; self.color = color
            }
        }

        public struct Rule: Sendable {
            public var rect: CGRect, how: PlacedRect.Rule, color: RGBA?
            public init(_ rect: CGRect, _ how: PlacedRect.Rule = .solid, color: RGBA?) { self.rect = rect; self.how = how; self.color = color }
        }

        /// A part of an outline (a root, a stretched arrow): what of it is in `box` shows.
        public struct Outline: Sendable {
            /// SVG path data, how large a step of it is, and where its own (0, 0) is.
            public var box: CGRect, path: String, scale: CGSize, origin: CGPoint, color: RGBA?
            public init(_ box: CGRect, path: String, scale: CGSize, origin: CGPoint, color: RGBA?) {
                self.box = box; self.path = path; self.scale = scale; self.origin = origin; self.color = color
            }
        }

        public var words: [Words] = [], rules: [Rule] = [], outlines: [Outline] = []
        public init() {}
    }

    public let width: CGFloat
    /// How far over and under the baseline the line it stands in reaches at least.
    public let up: CGFloat, down: CGFloat
    public let ink: Ink
    /// The number of one on a line of its own, at the column's right edge.
    public let tag: (width: CGFloat, ink: Ink)?

    public init(width: CGFloat, up: CGFloat, down: CGFloat, ink: Ink, tag: (width: CGFloat, ink: Ink)? = nil) {
        self.width = width; self.up = up; self.down = down; self.ink = ink; self.tag = tag
    }

    /// Its box in text `size` large. `margin`: it has a line of its own, with that much over and under it.
    public func box(at size: CGFloat, alone margin: CGFloat? = nil) -> InlineRoom.Box {
        InlineRoom.Box(standing: CGSize(width: width * size, height: (up + down) * size), up: up * size, alone: margin)
    }
}

/// What a block's equations leave in it beside their ink.
public struct LaidEquations: Sendable {
    /// The colours some of its ink has of its own (``PlacedGlyph/tint``).
    public var tints: [RGBA] = []
    /// Where each is among the words, UTF-16: one is selected, marked and stepped over whole.
    public var ranges: [NSRange] = []
    /// Those with no layout yet, whose source is drawn.
    public var waits: [Equation] = []
    public init() {}

    /// The number `color` goes by, from 1; 0 for none, or when there are too many.
    mutating func tint(_ color: RGBA?) -> UInt8 {
        guard let color else { return 0 }
        if let index = tints.firstIndex(of: color) { return UInt8(index + 1) }
        guard tints.count < 255 else { return 0 }
        tints.append(color)
        return UInt8(tints.count)
    }

    /// The equation `index` is inside of, not at an end of.
    func inside(_ index: Int) -> NSRange? { ranges.first { $0.location < index && index < NSMaxRange($0) } }

    /// `lower..<upper` with the whole of every equation it has some of.
    func whole(_ lower: Int, _ upper: Int) -> (Int, Int) {
        guard lower < upper, !ranges.isEmpty else { return (lower, upper) }
        return ranges.reduce((lower, upper)) { span, range in
            range.location < upper && NSMaxRange(range) > lower ? (min(span.0, range.location), max(span.1, NSMaxRange(range))) : span
        }
    }
}

/// Equations as a block draws them.
public struct DrawnEquations {
    public var glyphs: [PlacedGlyph] = [], rects: [PlacedRect] = [], icons: [PlacedIcon] = []
    public var laid = LaidEquations()
    public init() {}

    /// The most of an outline one image holds, in points: a root over a long line is some side by side.
    private static let tile: CGFloat = 256

    /// Draws `ink` with its left edge and baseline at `origin`, in text `size` large and of `color`.
    public mutating func draw(_ ink: EquationLayout.Ink, at origin: CGPoint, size: CGFloat, color: ColorIndex, fonts: TranscriptFonts) {
        for words in ink.words {
            let font = CTFontCreateCopyWithAttributes(words.font, words.size * size, nil, nil), id = fonts.id(of: font), tint = laid.tint(words.color)
            for (glyph, x) in words.glyphs {
                var placed = PlacedGlyph(x: Float(origin.x + x * size), y: Float(origin.y + words.y * size), glyph: glyph, font: id, color: color)
                placed.tint = tint
                glyphs.append(placed)
            }
        }
        for rule in ink.rules {
            var placed = PlacedRect(rect: Self.box(rule.rect, at: origin, size), color: color, corners: 0)
            (placed.rule, placed.tint) = (rule.how, laid.tint(rule.color))
            rects.append(placed)
        }
        for outline in ink.outlines {
            let box = Self.box(outline.box, at: origin, size), tint = laid.tint(outline.color)
            for y in stride(from: 0, to: box.height, by: Self.tile) {
                for x in stride(from: 0, to: box.width, by: Self.tile) {
                    let part = CGRect(x: box.minX + x, y: box.minY + y, width: min(Self.tile, box.width - x), height: min(Self.tile, box.height - y))
                    let shape = IconOutline(path: outline.path, scale: CGSize(width: outline.scale.width * size, height: outline.scale.height * size),
                                            origin: CGPoint(x: (outline.origin.x - outline.box.minX) * size - x, y: (outline.origin.y - outline.box.minY) * size - y))
                    var icon = PlacedIcon(rect: part, name: shape.name, color: color)
                    (icon.outline, icon.tint) = (shape, tint)
                    icons.append(icon)
                }
            }
        }
    }

    private static func box(_ rect: CGRect, at origin: CGPoint, _ size: CGFloat) -> CGRect {
        CGRect(x: origin.x + rect.minX * size, y: origin.y + rect.minY * size, width: rect.width * size, height: rect.height * size)
    }
}

/// An icon's shape when it is a path of its own, not a drawing the host has by name.
public struct IconOutline: Sendable, Equatable {
    /// SVG path data; how large a step of it is and where its (0, 0) is in the icon's box, in points.
    public var path: String, scale: CGSize, origin: CGPoint
    /// Filled by the even-odd rule.
    public var evenOdd = false
    /// Drawn as a line along it, this many of its steps wide, not filled; `round`: with round ends and corners.
    public var line: CGFloat = 0, round = false
    /// The box of a disc that is left out of it, in points of the icon's.
    public var hole: CGRect?

    public init(path: String, scale: CGSize, origin: CGPoint) { self.path = path; self.scale = scale; self.origin = origin }

    /// What the glyph atlas keeps it by.
    var name: String {
        let cut = hole.map { "\($0.minX),\($0.minY),\($0.width)" } ?? ""
        return "outline:\(scale.width),\(scale.height),\(origin.x),\(origin.y):\(evenOdd ? "e" : "")\(line)\(round ? "r" : ""):\(cut):\(path)"
    }
}

extension TranscriptDocument {
    /// `layouts` came: the blocks that draw one's source are laid out again as the next frame needs them, which keeps the
    /// reader's place. Whether any is.
    @discardableResult
    public func setEquations(_ layouts: [Equation: EquationLayout]) -> Bool {
        let new = layouts.filter { context.equations[$0.key] == nil }
        guard !new.isEmpty else { return false }
        context.equations.merge(new) { $1 }
        let stale = cache.filter { $0.value.equations.waits.contains { new[$0] != nil } }.map(\.key)
        stale.forEach(markStale)
        return !stale.isEmpty
    }

    /// The equations of the blocks `near` whose source is drawn, in the order of `near`.
    public func equationsWaiting(in near: some Sequence<Int>) -> [Equation] {
        var seen: Set<Equation> = []
        return near.flatMap { items[Int(blocks[$0].item)].leaf(of: blocks[$0])?.equations ?? [] }
            .filter { context.equations[$0] == nil && seen.insert($0).inserted }
    }

    /// `position`, a step into an equation, at the end of it the step goes to.
    func pastEquation(_ position: TranscriptPosition, forward: Bool) -> TranscriptPosition {
        guard position.block < blockCount, let whole = laidBlock(position.block).block.equations.inside(position.index) else { return position }
        return TranscriptPosition(block: position.block, index: forward ? NSMaxRange(whole) : whole.location)
    }
}

extension RichLeaf {
    /// The equations among its words, in their order.
    var equations: [Equation] {
        guard case .table(let table) = kind else { return runs.compactMap(\.equation) }
        return table.rows.flatMap { row in row.flatMap { cell in cell.compactMap(\.equation) } }
    }
}

extension RichText {
    public var equations: Set<Equation> { Set(leaves.flatMap(\.equations)) }
}
