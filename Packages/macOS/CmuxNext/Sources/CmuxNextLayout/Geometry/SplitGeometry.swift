public import CoreGraphics

/// A divider in computed geometry. All rects use a top-left origin.
public nonisolated struct DividerGeometry: Hashable, Sendable {
    public var id: SplitID
    public var axis: SplitAxis
    /// Visible divider line.
    public var frame: CGRect
    /// Draggable area, centered on `frame` (`DividerBand`).
    public var hitFrame: CGRect
    /// The rect the split node divides; the drag maps pointer position into it.
    public var container: CGRect
    /// Smallest extent along `axis` that child `a` (the leading or top side)
    /// and child `b` need so every pane inside keeps `LayoutStyle.minimumPaneSize`.
    public var minimumA: CGFloat = 0
    public var minimumB: CGFloat = 0
}

/// Frames for one split tree.
public nonisolated struct SplitLayoutResult: Hashable, Sendable {
    public var panes: [PaneID: CGRect] = [:]
    public var dividers: [DividerGeometry] = []
}

/// Frame computation for split trees, run by cmux-layout-reducer (`split_geometry.rs`, ops `layout_geometry_split_*`).
/// Coordinates are top-left origin (views in this module are flipped).
public nonisolated enum SplitGeometry {
    /// Computes pane and divider frames for `node` filling `rect`.
    /// Edges are rounded to `scale` so panes never straddle device pixels.
    public static func layout(_ node: SplitNode, in rect: CGRect, style: LayoutStyle, scale: CGFloat = 2) -> SplitLayoutResult {
        struct Request: Encodable { var node: SplitNode, rect: SplitWire.Rect, style: SplitWire.Style, scale: Double }
        struct Pane: Decodable { var pane: PaneID, frame: SplitWire.Rect }
        struct Divider: Decodable {
            var id: SplitID, axis: SplitAxis, frame, hitFrame, container: SplitWire.Rect, minimumA, minimumB: Double
        }
        struct Reply: Decodable { var panes: [Pane], dividers: [Divider] }
        let request = Request(node: node, rect: SplitWire.Rect(rect), style: SplitWire.Style(style), scale: Double(scale))
        guard let reply: Reply = LayoutRules.call("layout_geometry_split_layout", request) else { return SplitLayoutResult() }
        var result = SplitLayoutResult()
        for pane in reply.panes { result.panes[pane.pane] = pane.frame.cgRect }
        result.dividers = reply.dividers.map {
            DividerGeometry(id: $0.id, axis: $0.axis, frame: $0.frame.cgRect, hitFrame: $0.hitFrame.cgRect,
                            container: $0.container.cgRect, minimumA: CGFloat($0.minimumA), minimumB: CGFloat($0.minimumB))
        }
        return result
    }

    /// Smallest size `node` can take with every pane at least
    /// `style.minimumPaneSize`: a same-axis chain adds its children and
    /// dividers, a perpendicular split takes the larger child.
    public static func minimumSize(of node: SplitNode, style: LayoutStyle) -> CGSize {
        if case .leaf = node { return style.minimumPaneSize }
        struct Request: Encodable { var node: SplitNode, style: SplitWire.Style }
        let reply: SplitWire.Size? = LayoutRules.call("layout_geometry_split_minimum",
                                                      Request(node: node, style: SplitWire.Style(style)))
        return reply?.cgSize ?? style.minimumPaneSize
    }

    /// The ratio that puts a divider under `pointer` (a coordinate along the
    /// split axis, same space as `container`). `grabOffset` is where inside
    /// the divider the drag started, so the divider does not jump on press.
    /// `minimumA` and `minimumB` are the children's minimum extents
    /// (`DividerGeometry`); nil means a single pane on that side. A divider
    /// within `snapDistance` points of one of `snaps` (ratios) lands on it,
    /// if both sides keep their minimums there.
    public static func ratio(
        forPointer pointer: CGFloat,
        grabOffset: CGFloat = 0,
        container: CGRect,
        axis: SplitAxis,
        style: LayoutStyle,
        minimumA: CGFloat? = nil,
        minimumB: CGFloat? = nil,
        snaps: [Double] = [],
        snapDistance: CGFloat = 0
    ) -> Double {
        struct Request: Encodable {
            var pointer, grabOffset: Double, container: SplitWire.Rect, axis: SplitAxis, style: SplitWire.Style
            var minimumA, minimumB: Double?, snaps: [Double], snapDistance: Double
        }
        let request = Request(pointer: Double(pointer), grabOffset: Double(grabOffset), container: SplitWire.Rect(container),
                              axis: axis, style: SplitWire.Style(style), minimumA: minimumA.map(Double.init),
                              minimumB: minimumB.map(Double.init), snaps: snaps, snapDistance: Double(snapDistance))
        let reply: Double? = LayoutRules.call("layout_geometry_split_ratio", request)
        return reply ?? 0.5
    }

    public static func roundToPixel(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        return (value * scale).rounded() / scale
    }

    static func ceilToPixel(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        return (value * scale - 0.001).rounded(.up) / scale
    }

    static func floorToPixel(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        return (value * scale + 0.001).rounded(.down) / scale
    }
}

extension CGSize {
    /// Width for a horizontal split, height for a vertical one.
    nonisolated func extent(along axis: SplitAxis) -> CGFloat {
        axis == .horizontal ? width : height
    }
}

/// The JSON shapes of cmux-layout-reducer's split geometry ops: a rect is `{x, y, w, h}`, a size `{width, height}`.
nonisolated enum SplitWire {
    struct Rect: Codable, Hashable, Sendable {
        var x, y, w, h: Double
        init(_ rect: CGRect) { (x, y, w, h) = (rect.origin.x, rect.origin.y, rect.size.width, rect.size.height) }
        var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    }

    struct Size: Codable {
        var width, height: Double
        init(_ size: CGSize) { (width, height) = (size.width, size.height) }
        var cgSize: CGSize { CGSize(width: width, height: height) }
    }

    /// The parts of `LayoutStyle` split geometry reads.
    struct Style: Encodable {
        var minimumPaneSize: Size, dividerThickness, dividerHitThickness: Double
        init(_ style: LayoutStyle) {
            minimumPaneSize = Size(style.minimumPaneSize)
            dividerThickness = Double(style.dividerThickness)
            dividerHitThickness = Double(style.effectiveDividerHitThickness)
        }
    }
}
