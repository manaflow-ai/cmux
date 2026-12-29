import AppKit

/// The mask on the clip of a pane under a zoom's or an unzoom's moving pane: four opaque parts around a hole (above,
/// below, left, right) that is that pane's rect, so the pane under it shows only outside it.
///
/// A pane whose ground is clear (a docked Home in a glass or art window) hides nothing under it: without this mask a
/// covered or returning pane showed through it for the whole move (``PaneCommitMotion``). The hole goes with the
/// moving pane on the same additive springs (``moveHole(from:_:)``). Each part's frame is linear in the hole's edges
/// over an extent that holds every hole of the move, so a part that moves from one hole to the other is the part
/// of the hole between them at each point of the spring: a hole cut to the mask's bounds would not be.
nonisolated final class PaneHoleMaskLayer: CALayer {
    /// The moving pane host whose hole this mask cuts, so interrupted acts reuse the same layer and additive moves.
    var cutterID: ObjectIdentifier?
    struct PlacementKey: Equatable, Sendable {
        let bounds: CGRect
        let hole: CGRect
        let extent: CGRect
    }

    /// The extent that the parts fill: monotonically unioned across acts so reused additive moves never drift.
    private(set) var extent: CGRect = .zero
    private(set) var appliedPlacement: PlacementKey?
    private var appliedParts: (CGRect, CGRect, CGRect, CGRect)?
    private(set) var placementApplyCount = 0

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
        let source = layer as? PaneHoleMaskLayer
        cutterID = source?.cutterID
        extent = source?.extent ?? .zero
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    private var parts: [CALayer] { sublayers ?? [] }

    /// Puts the mask over `bounds` (the masked layer's coordinates) with its hole at `hole`, from a move that starts
    /// with the hole at `old` (both in the mask's coordinates). The caller disables implicit actions.
    func place(_ bounds: CGRect, hole: CGRect, from old: CGRect) {
        let needed = CGRect(origin: .zero, size: bounds.size).union(hole).union(old).insetBy(dx: -1, dy: -1)
        let nextExtent = extent.isEmpty ? needed : extent.union(needed)
        let key = PlacementKey(bounds: bounds, hole: hole, extent: nextExtent)
        let currentParts = parts
        if appliedPlacement == key,
           frame == bounds,
           extent == nextExtent,
           let cached = appliedParts,
           currentParts.count == 4,
           currentParts[0].frame == cached.0,
           currentParts[1].frame == cached.1,
           currentParts[2].frame == cached.2,
           currentParts[3].frame == cached.3 {
            return
        }
        if frame != bounds { frame = bounds }
        extent = nextExtent
        let next = Self.partRects(around: hole, in: nextExtent)
        if currentParts.count >= 4 {
            if currentParts[0].frame != next.0 { currentParts[0].frame = next.0 }
            if currentParts[1].frame != next.1 { currentParts[1].frame = next.1 }
            if currentParts[2].frame != next.2 { currentParts[2].frame = next.2 }
            if currentParts[3].frame != next.3 { currentParts[3].frame = next.3 }
        }
        appliedPlacement = key
        appliedParts = next
        placementApplyCount += 1
    }

    /// The hole goes from `old` (the mask's coordinates) to where ``place(_:hole:from:)`` put it. `move` gets each
    /// part with how far its origin is from its place at the start, and how much larger it is then; it puts that
    /// move on the part's layer.
    func moveHole(from old: CGRect, _ move: (CALayer, CGPoint, CGSize) -> Void) {
        let currentParts = parts
        guard currentParts.count >= 4 else { return }
        let from = Self.partRects(around: old, in: extent)
        Self.applyMove(part: currentParts[0], from: from.0, move)
        Self.applyMove(part: currentParts[1], from: from.1, move)
        Self.applyMove(part: currentParts[2], from: from.2, move)
        Self.applyMove(part: currentParts[3], from: from.3, move)
    }

    private static func applyMove(part: CALayer, from: CGRect, _ move: (CALayer, CGPoint, CGSize) -> Void) {
        let now = part.frame
        let origin = CGPoint(x: from.minX - now.minX, y: from.minY - now.minY)
        let size = CGSize(width: from.width - now.width, height: from.height - now.height)
        if origin != .zero || size != .zero { move(part, origin, size) }
    }

    private static func partRects(around hole: CGRect, in extent: CGRect) -> (CGRect, CGRect, CGRect, CGRect) {
        (CGRect(x: extent.minX, y: extent.minY, width: extent.width, height: hole.minY - extent.minY),
         CGRect(x: extent.minX, y: hole.maxY, width: extent.width, height: extent.maxY - hole.maxY),
         CGRect(x: extent.minX, y: hole.minY, width: hole.minX - extent.minX, height: hole.height),
         CGRect(x: hole.maxX, y: hole.minY, width: extent.maxX - hole.maxX, height: hole.height))
    }

    /// The four parts of `extent` around `hole` (above, below, left, right); `hole` is inside `extent`.
    static func rects(around hole: CGRect, in extent: CGRect) -> [CGRect] {
        let r = partRects(around: hole, in: extent)
        return [r.0, r.1, r.2, r.3]
    }
}
