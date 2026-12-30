#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The thread line that joins an inline reply's quote to the reply, as
/// Messages draws it (`CKReplyLineView`): a 4 pt line in its own column at
/// the transcript's leading edge, whichever side the quote and the reply
/// are on. An end on the trailing side turns into a level arm toward that
/// bubble, at its middle; an end on the leading side meets the bubble
/// itself (the line drops from the quote's bottom edge, or stops just above
/// the reply). So Messages draws `L` for my reply to their message, `⌐` for
/// their reply to mine and `[` for my reply to my own message.
///
/// Measured on an iPhone 17 Pro Max (iOS 27, 3x, 20 pt margins) and read from
/// `CKReplyLineView` itself (simulator Messages, iOS 26.5): the line's center
/// runs 16 pt in from the margin, its arms end 32 pt further in
/// (`replyLineViewMaxWidth` 36 less the 4 pt width), an arm sits 2 pt under
/// its bubble's middle, a line under a quote starts 1.33 pt below the
/// quote's edge and one above a reply stops 7 pt short of it
/// (`replyLineViewVerticalPadding`, round cap).
///
/// A corner is the corner of UIKit's rounded rectangle at
/// `replyLineBracketRadius` 21 (the continuous curve, three cubic segments
/// that reach 1.53 radii along each side), each offset held to the room that
/// side has: the arm's 32 pt, and down the line whatever lies between the
/// arm and the line's end. So above a reply 13 pt under its quote the curve
/// leaves the arm's end at once and is still turning where the line stops
/// (`leastPieceRoom`).
/// Read from `CKReplyLineView`'s own path (simulator Messages, iOS 26.5,
/// 2026-12-10): `M 32,0 C 22.86,0 18.24,0 13.26,1.57 C 7.83,3.55 3.55,7.83
/// 1.57,13.26 C 0,18.24 0,22.86 0,25.33` for a line that ends 25.33 pt under
/// its arm. Until then this drew a circular 19 pt arc between straight ends,
/// a tighter corner than Messages'.
/// Top-left-origin coordinates, the cell's.
public struct ConversationReplyThread: Equatable, Sendable {
    /// Where the line ends at the quote (top) or at the reply (bottom).
    public enum End: Equatable, Sendable {
        /// A level arm toward a bubble on the trailing side, at this y.
        case arm(y: CGFloat)
        /// The line itself stops at this y, beside a bubble on the leading side.
        case cap(y: CGFloat)

        public var y: CGFloat {
            switch self {
            case let .arm(y), let .cap(y): y
            }
        }
    }

    /// The x the line runs down (its center).
    public var columnX: CGFloat
    public var top: End
    public var bottom: End
    /// Set where the line loops once beside a bubble on its way down.
    public var loop: Loop?

    /// The loop Messages draws beside a reply of mine when the block goes on
    /// to a reply of theirs: where the line passes that bubble it leans in
    /// 2.75 pt, circles once (a 6.6 pt circle whose center is 9.9 pt in from
    /// the column, level with the bubble's middle) and leans back out, between
    /// the bubble's top and bottom edges. Read from `CKReplyLineView`'s own
    /// path (simulator Messages, iOS 27.2, 2026-12-10), beside a one-line
    /// bubble whose middle is at 613.90: `L 32,593.73 C 32,601.23 33.65,610.25
    /// 34.75,613.90 C 35.85,617.54 38.25,620.50 41.90,620.50 C 45.55,620.50
    /// 48.50,617.54 48.50,613.90 C 48.50,610.25 45.55,607.30 41.90,607.30 C
    /// 38.25,607.30 35.85,610.25 34.75,613.90 C 33.65,617.54 32,626.57
    /// 32,634.07`.
    public struct Loop: Equatable, Sendable {
        /// The bubble's top edge, middle and bottom edge.
        public var top: CGFloat
        public var middle: CGFloat
        public var bottom: CGFloat

        public init(top: CGFloat, middle: CGFloat, bottom: CGFloat) {
            self.top = top
            self.middle = middle
            self.bottom = bottom
        }

        public init(beside bubble: CGRect) {
            self.init(top: bubble.minY, middle: bubble.midY, bottom: bubble.maxY)
        }

        /// How far under the bubble's top the line's first control sits (and
        /// above its bottom, the last).
        static let lean: CGFloat = 7.5
        /// The six curves, as offsets from (column, middle): each piece's two
        /// controls and its end. The first control of the first piece and the
        /// second of the last are on the column, `lean` inside the bubble's
        /// edges; the last piece ends on the column at the bubble's bottom.
        static let pieces: [(c1: (CGFloat, CGFloat)?, c2: (CGFloat, CGFloat)?, to: (CGFloat, CGFloat)?)] = [
            (nil, (1.65, -3.65), (2.75, 0)),
            ((3.85, 3.64), (6.25, 6.60), (9.90, 6.60)),
            ((13.55, 6.60), (16.50, 3.64), (16.50, 0)),
            ((16.50, -3.65), (13.55, -6.60), (9.90, -6.60)),
            ((6.25, -6.60), (3.85, -3.65), (2.75, 0)),
            ((1.65, 3.64), nil, nil),
        ]
    }

    /// `replyLineWidth`.
    public static let lineWidth: CGFloat = 4
    /// From the transcript margin to the line's center: `CKReplyLineView`
    /// starts 14 pt in and draws its line 2 pt inside itself.
    public static let columnInset: CGFloat = 16
    /// From the line's center to an arm's end (its center).
    public static let armLength: CGFloat = 32
    /// `replyLineBracketRadius`: the radius of the rounded rectangle whose
    /// corner the line turns on.
    public static let bracketRadius: CGFloat = 21
    /// An arm sits this far under its bubble's middle: the line's view ends
    /// level with the middle (2.0 under a quote's in Messages' own path; 2.17
    /// beside a one-line bubble, whose middle is off the pixel grid).
    public static let armDrop: CGFloat = 2
    /// A line under a leading quote starts this far below its bottom edge.
    public static let quoteGap: CGFloat = 4.0 / 3
    /// A line above a leading reply stops this far above it.
    public static let replyGap: CGFloat = 7

    public init(columnX: CGFloat, top: End, bottom: End, loop: Loop? = nil) {
        self.columnX = columnX
        self.top = top
        self.bottom = bottom
        self.loop = loop
    }

    /// The thread for one transcript row. `quote` and `reply` are the
    /// bubbles' bodies (no tails); `columnX` is the line's center (a group's
    /// avatar column, or `margin + columnInset`); `replyAvatarTop` stops a
    /// line above a group reply's avatar instead of its bubble.
    public static func row(
        quote: CGRect,
        quoteSide: ConversationBubbleGeometry.Side,
        reply: CGRect,
        replySide: ConversationBubbleGeometry.Side,
        columnX: CGFloat,
        replyAvatarTop: CGFloat? = nil
    ) -> ConversationReplyThread {
        let top: End = quoteSide == .trailing
            ? .arm(y: quote.midY + armDrop)
            : .cap(y: quote.maxY + quoteGap)
        var bottom: End = replySide == .trailing
            ? .arm(y: reply.midY + armDrop)
            : .cap(y: min(reply.minY, replyAvatarTop ?? reply.minY) - replyGap)
        // From a quote of mine to a reply of theirs the line is the corner
        // alone: it ends where the corner does, however far down the reply is
        // (under "2 Replies" Messages' line ends 32.10 pt under its arm, 1.2 pt
        // short of the usual 7 pt above the reply).
        if case let .arm(armY) = top, case let .cap(capY) = bottom {
            bottom = .cap(y: min(capY, armY + cornerReach))
        }
        return ConversationReplyThread(columnX: columnX, top: top, bottom: bottom)
    }

    /// How far down the line each corner may reach: all of it for one corner,
    /// half each for a bracket's two, and no further than a loop's start.
    public var cornerRoom: CGFloat {
        let span = max(0, bottom.y - top.y)
        if case .arm = top, case .arm = bottom { return span / 2 }
        if let loop, case .arm = top { return min(span, max(0, loop.top - top.y)) }
        return span
    }

    /// How far above its row's bottom a line that runs on below ends when
    /// the next row, their reply, draws none of it: at that row's own end,
    /// `replyGap` above their bubble (Messages, iOS 27.2: after the loop
    /// beside "Beta two" the line ends 3 pt under it and 7 pt above "Beta
    /// three theirs", short of where the tail hangs). `spacing` is the gap
    /// between the rows and `nextEnd` the next row's line end in its own
    /// coordinates; zero where that row carries the line on.
    public static func shortfall(beforeNextRowAfter spacing: CGFloat, nextEnd: CGFloat) -> CGFloat {
        max(0, -(spacing + nextEnd))
    }

    /// A whole corner's reach down the line from its arm.
    public static var cornerReach: CGFloat { corner[corner.count - 1].to.1 * bracketRadius }

    /// One corner's curve, from its arm's end to where it joins the line:
    /// offsets from the corner point, `along` the arm and `down` the line,
    /// as multiples of the radius. UIKit's rounded rectangle.
    private static let corner: [(c1: (CGFloat, CGFloat), c2: (CGFloat, CGFloat), to: (CGFloat, CGFloat))] = [
        ((1.088_493, 0), (0.868_407, 0), (0.631_494, 0.074_911)),
        ((0.372_824, 0.169_060), (0.169_060, 0.372_824), (0.074_911, 0.631_494)),
        ((0, 0.868_407), (0, 1.088_493), (0, 1.528_665)),
    ]

    /// A piece of the corner is drawn when the line has this much room past
    /// where the piece starts; a shorter line ends on the piece before, still
    /// turning (the real phone's reply right under its quote: the line ends
    /// 13.1 pt under its arm, 1.6 pt short of the column, where the second
    /// piece ends; the third would start there).
    static let leastPieceRoom: CGFloat = 0.5

    /// The corner at `y` as its points in order from the arm's end: the
    /// start, then each drawn piece's two controls and end. `down` is +1 for
    /// a corner under its arm, -1 for one over it.
    private func cornerPoints(at y: CGFloat, down: CGFloat) -> [CGPoint] {
        let r = Self.bracketRadius
        let room = cornerRoom
        func point(_ offset: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: columnX + min(offset.0 * r, Self.armLength), y: y + down * min(offset.1 * r, room))
        }
        var points = [CGPoint(x: columnX + Self.armLength, y: y)]
        var start: CGFloat = 0
        for (index, piece) in Self.corner.enumerated() {
            if index > 0, room < start + Self.leastPieceRoom { break }
            points += [point(piece.c1), point(piece.c2), point(piece.to)]
            start = piece.to.1 * r
        }
        return points
    }

    public var path: CGPath {
        let path = CGMutablePath()
        // A corner that stopped short of its last piece ends beside the column: no line joins it.
        let whole = 1 + 3 * Self.corner.count
        switch top {
        case let .arm(y):
            let points = cornerPoints(at: y, down: 1)
            path.move(to: points[0])
            for index in stride(from: 1, to: points.count, by: 3) {
                path.addCurve(to: points[index + 2], control1: points[index], control2: points[index + 1])
            }
            if points.count < whole, case .cap = bottom { return path }
        case let .cap(y):
            path.move(to: CGPoint(x: columnX, y: y))
        }
        switch bottom {
        case let .arm(y):
            // The same corner walked from the line to the arm: its pieces
            // backwards, each with its controls exchanged.
            let points = cornerPoints(at: y, down: -1)
            let joins = points.count == whole
            if joins {
                path.addLine(to: CGPoint(x: columnX, y: max(path.currentPoint.y, points[points.count - 1].y)))
            } else if case .cap = top {
                path.move(to: points[points.count - 1])
            }
            for index in stride(from: points.count - 3, through: 1, by: -3) {
                path.addCurve(to: points[index - 1], control1: points[index + 1], control2: points[index])
            }
        case let .cap(y):
            if let loop { addLoop(loop, to: path) }
            path.addLine(to: CGPoint(x: columnX, y: max(path.currentPoint.y, y)))
        }
        return path
    }

    /// The loop beside a bubble, from the line above it to the bubble's bottom
    /// edge. A bubble that starts above the line's own start gets no loop.
    private func addLoop(_ loop: Loop, to path: CGMutablePath) {
        guard loop.top >= path.currentPoint.y, loop.bottom > loop.top else { return }
        func point(_ offset: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: columnX + offset.0, y: loop.middle + offset.1)
        }
        path.addLine(to: CGPoint(x: columnX, y: loop.top))
        let lean = min(Loop.lean, (loop.bottom - loop.top) / 2)
        for piece in Loop.pieces {
            path.addCurve(
                to: piece.to.map(point) ?? CGPoint(x: columnX, y: loop.bottom),
                control1: piece.c1.map(point) ?? CGPoint(x: columnX, y: loop.top + lean),
                control2: piece.c2.map(point) ?? CGPoint(x: columnX, y: loop.bottom - lean)
            )
        }
    }
}
