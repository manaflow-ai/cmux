public import AppKit

public extension CALayer {
    /// The rounded content card below the top tab row, also read by Chromium's child-window clip.
    static let cmuxCardClipName = "cmux.cardClip"

    /// The name of the layer mask the column strip puts on a pane that
    /// scrolled under a docked column or past the strip's edge
    /// (`PaneHostView.setStripClip`). A Chromium page is a child window that
    /// no layer mask reaches, so its clip shape reads this one by name
    /// (`CEFClipShape.clips(around:)`), not any other mask on an ancestor.
    static let cmuxStripClipName = "cmux.stripClip"
}

/// That mask's layer: it carries the rects (the masked view's coordinates) a pane in front covers
/// inside the mask's frame, which a Chromium page leaves out of its clip shape too. Typed, so the
/// clip reads them without a key-value lookup (crash ratchet). The mask leaves them out of the
/// layer content as well (`place(_:cutouts:scale:)`): a pane growing over a corner of this one (a zoom)
/// has transparent padding, and this pane must not show through it.
public nonisolated final class StripClipMaskLayer: CALayer {
    struct PlacementKey: Equatable, Sendable {
        let frame: CGRect
        let cutouts: [CGRect]
        let scale: CGFloat
    }

    private static let opaqueBlack = CGColor(gray: 0, alpha: 1)
    public private(set) var cutouts: [CGRect] = []
    /// Last placement committed to this mask layer, skipping redundant CSG and layer writes on steady-state frames.
    private(set) var appliedPlacement: PlacementKey?
    /// The mask with holes: the frame less the cutouts. Nil without cutouts, when the plain opaque
    /// background is the mask.
    private var holes: CAShapeLayer?

    private static var maskActions: [String: any CAAction] {
        ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "backgroundColor": NSNull(), "sublayers": NSNull()]
    }

    private static var holeActions: [String: any CAAction] {
        ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "path": NSNull(),
         "contentsScale": NSNull(), "fillColor": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull()]
    }

    public override init() {
        super.init()
        actions = Self.maskActions
    }

    public override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? StripClipMaskLayer {
            cutouts = other.cutouts
            appliedPlacement = other.appliedPlacement
        }
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        actions = Self.maskActions
    }

    /// Shows the masked layer inside `frame` less `cutouts` (both in the masked layer's
    /// coordinates), as a Chromium page's clip shape does (`CEFClipShape.path`: the union of the
    /// cutouts subtracted), rendered at `scale`. The caller disables implicit actions.
    public func place(_ frame: CGRect, cutouts: [CGRect], scale: CGFloat) {
        let key = PlacementKey(frame: frame, cutouts: cutouts, scale: scale)
        if appliedPlacement == key { return }
        appliedPlacement = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if self.frame != frame { self.frame = frame }
        self.cutouts = cutouts
        let localBounds = bounds
        var path: CGPath?
        for cutout in cutouts {
            let hole = cutout.offsetBy(dx: -frame.minX, dy: -frame.minY).intersection(localBounds)
            guard !hole.isNull, hole.width > 0.01, hole.height > 0.01 else { continue }
            path = (path ?? CGPath(rect: localBounds, transform: nil)).subtracting(CGPath(rect: hole, transform: nil))
        }
        guard let path else {
            if let existing = holes {
                existing.removeFromSuperlayer()
                holes = nil
            }
            if backgroundColor != Self.opaqueBlack { backgroundColor = Self.opaqueBlack }
            return
        }
        let shape = holes ?? {
            let shape = CAShapeLayer()
            shape.actions = Self.holeActions
            shape.fillColor = Self.opaqueBlack
            addSublayer(shape)
            holes = shape
            return shape
        }()
        if backgroundColor != nil { backgroundColor = nil }
        if shape.frame != localBounds { shape.frame = localBounds }
        if shape.contentsScale != scale { shape.contentsScale = scale }
        shape.path = path
    }
}
