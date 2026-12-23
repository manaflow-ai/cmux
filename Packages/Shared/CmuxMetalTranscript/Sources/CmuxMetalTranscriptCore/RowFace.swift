import CoreGraphics
import Foundation

/// A row as its page laid it out (webviews metalRows/face.ts, whose `MetalFace` this is), for one the presenter has no drawing of its
/// own for: where each word, icon and box of it is, and what each looks like at rest and under the pointer. Lengths are in points from
/// the column's left edge and the row's top; a colour is a place in the page's own table (``TranscriptPalette/paints``), so another
/// theme changes that table alone.
public struct RowFace: Codable, Equatable, Sendable {
    /// One thing it draws: words (`t`), an icon of the pack (`icon`), an outline (`d`), a picture (`img`), or a box.
    public struct Piece: Codable, Equatable, Sendable {
        public var r: [Double]
        /// Its colour at rest, and the one it has instead with the pointer on a spot: pairs of a spot's place and a colour's.
        public var c: Int, on: [[Int]]?
        public var t: String?, px: Double?, wt: Double?, it: Bool?, mono: Bool?, tab: Bool?, ls: Double?
        /// The words go on past `r`: what ends them there ("": nothing does, they are cut off).
        public var cut: String?
        /// What stands between the words before these and them in what is copied, and whether Find leaves them out or a selection does.
        public var gap: String?, skip: Bool?, still: Bool?
        /// `row`: in a line's own cut of it; `turned`: a quarter to the right.
        public var icon: String?, row: Bool?, turned: Bool?
        /// SVG path data; how large a step of it is and where its (0, 0) is in `r`; whether it fills by the even-odd rule; and a disc
        /// that is left out of it, by its middle and its radius.
        public var d: String?, o: [Double]?, even: Bool?, hole: [Double]?
        /// A picture its page hands over by this name (``RichPicture/sent(_:)``), over what comes before it; `fill`: cut to fill its box.
        public var img: String?, fill: Bool?
        /// Drawn as a line this wide, along an outline or inside a box's edges. `round`: a box's or a picture's corners; or that the line has round ends.
        public var line: Double?, round: Double?

        public init(_ r: [Double], _ c: Int) { self.r = r; self.c = c }
        public var box: CGRect { RowFace.box(r) }
    }

    /// Somewhere the pointer can be on it: the last one it is on counts, which is in those before it that it is on too.
    public struct Spot: Codable, Equatable, Sendable {
        public var r: [[Double]]
        /// What a click on it runs; nil: nothing, it only looks otherwise there, or says more.
        public var press: String?
        public var label: String?, tip: String?
        /// The page has a hover card about it; a press opens a menu; it cannot be pressed now.
        public var card: Bool?, menu: Bool?, off: Bool?

        public init(_ r: [[Double]], press: String? = nil) { self.r = r; self.press = press }
        public var boxes: [CGRect] { r.map(RowFace.box) }
    }

    /// How wide the column was it was laid out in, and how tall it is.
    public var w: Double, h: Double
    public var at: [Piece], spots: [Spot]?
    /// A selection takes its words.
    public var select: Bool?

    public init(w: Double, h: Double, at: [Piece], spots: [Spot]? = nil, select: Bool? = nil) {
        self.w = w; self.h = h; self.at = at; self.spots = spots; self.select = select
    }

    /// The colours it names.
    public var slots: Set<Int> { Set(at.flatMap { piece in [piece.c] + (piece.on ?? []).compactMap { $0.count == 2 ? $0[1] : nil } }) }

    private static func box(_ r: [Double]) -> CGRect { r.count == 4 ? CGRect(x: r[0], y: r[1], width: r[2], height: r[3]) : .zero }
}

/// What a block that draws a ``RowFace`` has beside its ink.
public struct LaidFace: Sendable {
    /// A colour at rest and with the pointer on some of the block's controls, by their places.
    public struct Paint: Hashable, Sendable {
        public var rest: Int, on: [Int: Int]
        public init(rest: Int, on: [Int: Int] = [:]) { self.rest = rest; self.on = on }
    }

    public private(set) var paints: [Paint] = []
    /// The parts of the block's text that Find reads, UTF-16.
    public var searched: [Range<Int>] = []
    public init() {}

    /// The number `paint` goes by in the block's ink (``PlacedGlyph/tint``), from 1; 0, the ink's own colour, when there are too many.
    public mutating func number(_ paint: Paint) -> UInt8 {
        if let index = paints.firstIndex(of: paint) { return UInt8(index + 1) }
        guard paints.count < 255 else { return 0 }
        paints.append(paint)
        return UInt8(paints.count)
    }

    /// The colour of ink `number` with the pointer on control `hovered`; nil for ink of its own colour.
    public func color(_ number: UInt8, hovered: Int?, of palette: TranscriptPalette) -> RGBA? {
        guard number > 0, Int(number) <= paints.count else { return nil }
        let paint = paints[Int(number) - 1], slot = hovered.flatMap { paint.on[$0] } ?? paint.rest
        return palette.paints.indices.contains(slot) ? palette.paints[slot] : nil
    }
}
