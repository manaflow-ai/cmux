import AppKit

/// One mask on the clip of a pane under another pane in a pane's move: four opaque parts around a hole (above, below,
/// left, right) that is the other pane's rect, so the pane under it shows only outside it. A pane under several panes
/// has one mask for each, each the mask of the one before (`PaneCommitMotion+Cut`): it shows where none of them is.
///
/// A pane whose ground is clear (a docked Home in a glass or art window) hides nothing under it: without this mask a
/// covered or returning pane showed through it for the whole move (``PaneCommitMotion``). The hole goes with the
/// other pane on that pane's own additive springs (``moveHole(by:size:_:)``, once for each move in flight). Each part's
/// frame is linear in the hole's edges over an extent that holds every place of the hole in the move, so a part that
/// moves is the part of the extent beside the hole at each point of each spring: a hole cut to the mask's bounds
/// would not be.
nonisolated final class PaneHoleMaskLayer: CALayer {
    /// The extent that the parts fill: the mask's bounds and each place of the hole in the move.
    private var extent: CGRect = .zero
    /// Where the hole is at rest.
    private var hole: CGRect = .zero
    /// The pane host whose rect is the hole: a second act finds this mask by it.
    var cutter: ObjectIdentifier?

    override init() {
        super.init()
        for _ in 0..<4 {
            let part = CALayer()
            part.backgroundColor = NSColor.black.cgColor // a mask reads alpha only
            addSublayer(part)
        }
    }

    override init(layer: Any) {
        super.init(layer: layer)
        let other = layer as? PaneHoleMaskLayer
        extent = other?.extent ?? .zero
        hole = other?.hole ?? .zero
        cutter = other?.cutter
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    private var parts: [CALayer] { sublayers ?? [] }

    /// Puts the mask over `bounds` (the masked layer's coordinates) with its hole at `hole` at rest; `reach` holds every
    /// place of the hole in the moves to come (both in the mask's coordinates). Takes each move of the parts away. The
    /// caller disables implicit actions.
    func place(_ bounds: CGRect, hole: CGRect, reach: CGRect) {
        frame = bounds
        self.hole = hole
        extent = CGRect(origin: .zero, size: bounds.size).union(hole).union(reach).insetBy(dx: -1, dy: -1)
        for (part, rect) in zip(parts, Self.rects(around: hole, in: extent)) {
            part.removeAllAnimations()
            part.frame = rect
        }
    }

    /// One move of the hole: it starts `origin` away from its rest and `size` larger, and goes to its rest. `move` gets
    /// each part with how far its origin is from its place at the start, and how much larger it is then; it puts that
    /// move on the part's layer. Moves add: each one of the other pane's moves in flight is one call.
    func moveHole(by origin: CGPoint, size: CGSize, _ move: (CALayer, CGPoint, CGSize) -> Void) {
        let from = CGRect(x: hole.minX + origin.x, y: hole.minY + origin.y, width: hole.width + size.width, height: hole.height + size.height)
        for (part, (start, now)) in zip(parts, zip(Self.rects(around: from, in: extent), Self.rects(around: hole, in: extent))) {
            let shift = CGPoint(x: start.minX - now.minX, y: start.minY - now.minY)
            let grow = CGSize(width: start.width - now.width, height: start.height - now.height)
            if shift != .zero || grow != .zero { move(part, shift, grow) }
        }
    }

    /// The four parts of `extent` around `hole` (above, below, left, right); `hole` is inside `extent`. Each edge of
    /// each part is an edge of `hole` or of `extent`, so a part's frame is linear in the hole's edges.
    static func rects(around hole: CGRect, in extent: CGRect) -> [CGRect] {
        [CGRect(x: extent.minX, y: extent.minY, width: extent.width, height: hole.minY - extent.minY),
         CGRect(x: extent.minX, y: hole.maxY, width: extent.width, height: extent.maxY - hole.maxY),
         CGRect(x: extent.minX, y: hole.minY, width: hole.minX - extent.minX, height: hole.height),
         CGRect(x: hole.maxX, y: hole.minY, width: extent.maxX - hole.maxX, height: hole.height)]
    }
}
