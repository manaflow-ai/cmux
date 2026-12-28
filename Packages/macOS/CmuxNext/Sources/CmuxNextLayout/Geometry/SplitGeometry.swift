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

/// Pure frame computation for split trees. Coordinates are top-left origin
/// (views in this module are flipped).
public nonisolated enum SplitGeometry {
    /// Computes pane and divider frames for `node` filling `rect`.
    /// Edges are rounded to `scale` so panes never straddle device pixels.
    public static func layout(_ node: SplitNode, in rect: CGRect, style: LayoutStyle, scale: CGFloat = 2) -> SplitLayoutResult {
        if case let .leaf(pane) = node {
            return SplitLayoutResult(panes: [pane: rect], dividers: [])
        }
        var result = SplitLayoutResult()
        layout(node, in: rect, style: style, scale: scale, intoPanes: &result.panes, dividers: &result.dividers)
        return result
    }

    /// Computes pane and divider frames directly into caller-owned storage without allocating a
    /// per-column `SplitLayoutResult` dictionary or hashing `SplitID` keys.
    static func layout(_ node: SplitNode, in rect: CGRect, style: LayoutStyle, scale: CGFloat,
                       intoPanes panes: inout [PaneID: CGRect], dividers: inout [DividerGeometry]) {
        if case let .leaf(pane) = node {
            panes[pane] = rect
            return
        }
        // Child minimums of every split in one bottom-up pass indexed in pre-order: asking
        // `minimumSize` at each split walked its whole subtree again, so a deep tree cost
        // O(N * depth), a same-axis chain O(N^2). Flat pre-order indexing avoids Dictionary/Set
        // hashing and also handles repeated split ids (`split@<firstPane>` from a daemon without
        // split ids, LayoutHandleMap) in O(1).
        var minimums: [(a: CGSize, b: CGSize)] = []
        _ = collectMinimums(node, style: style, into: &minimums)
        panes.reserveCapacity(panes.count + minimums.count + 1)
        dividers.reserveCapacity(dividers.count + minimums.count)
        var cursor = 0
        layout(node, in: rect, style: style, scale: scale, minimums: minimums, cursor: &cursor, intoPanes: &panes, dividers: &dividers)
    }

    private static func collectMinimums(_ node: SplitNode, style: LayoutStyle, into minimums: inout [(a: CGSize, b: CGSize)]) -> CGSize {
        switch node {
        case .leaf:
            return style.minimumPaneSize
        case let .split(_, axis, _, a, b):
            let slot = minimums.count
            minimums.append((.zero, .zero))
            let first = collectMinimums(a, style: style, into: &minimums)
            let second = collectMinimums(b, style: style, into: &minimums)
            minimums[slot] = (first, second)
            return combine(first, second, axis: axis, divider: style.dividerThickness(for: axis))
        }
    }

    private static func combine(_ first: CGSize, _ second: CGSize, axis: SplitAxis, divider t: CGFloat) -> CGSize {
        switch axis {
        case .horizontal:
            CGSize(width: first.width + t + second.width, height: max(first.height, second.height))
        case .vertical:
            CGSize(width: max(first.width, second.width), height: first.height + t + second.height)
        }
    }

    private static func layout(_ node: SplitNode, in rect: CGRect, style: LayoutStyle, scale: CGFloat,
                               minimums: [(a: CGSize, b: CGSize)], cursor: inout Int,
                               intoPanes panes: inout [PaneID: CGRect], dividers: inout [DividerGeometry]) {
        switch node {
        case let .leaf(pane):
            panes[pane] = rect
        case let .split(id, axis, ratio, a, b):
            let t = style.dividerThickness(for: axis)
            let extent = axis == .horizontal ? rect.width : rect.height
            let available = max(0, extent - t)
            let childMinimums: (a: CGSize, b: CGSize)
            if cursor < minimums.count {
                childMinimums = minimums[cursor]
                cursor += 1
            } else {
                childMinimums = (minimumSize(of: a, style: style), minimumSize(of: b, style: style))
            }
            let minimumA = childMinimums.a.extent(along: axis)
            let minimumB = childMinimums.b.extent(along: axis)
            let aExtent = firstExtent(ratio: ratio, available: available, minimumA: minimumA, minimumB: minimumB, scale: scale)
            let aRect: CGRect
            let divider: CGRect
            let bRect: CGRect
            switch axis {
            case .horizontal:
                aRect = CGRect(x: rect.minX, y: rect.minY, width: aExtent, height: rect.height)
                divider = CGRect(x: rect.minX + aExtent, y: rect.minY, width: t, height: rect.height)
                bRect = CGRect(x: divider.maxX, y: rect.minY, width: max(0, rect.maxX - divider.maxX), height: rect.height)
            case .vertical:
                aRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: aExtent)
                divider = CGRect(x: rect.minX, y: rect.minY + aExtent, width: rect.width, height: t)
                bRect = CGRect(x: rect.minX, y: divider.maxY, width: rect.width, height: max(0, rect.maxY - divider.maxY))
            }
            let hit = DividerBand(axis: axis, center: axis == .horizontal ? divider.midX : divider.midY, lineThickness: t,
                                  hitThickness: style.effectiveDividerHitThickness,
                                  crossStart: axis == .horizontal ? rect.minY : rect.minX,
                                  crossLength: axis == .horizontal ? rect.height : rect.width, scale: scale).hit
            dividers.append(DividerGeometry(id: id, axis: axis, frame: divider, hitFrame: hit, container: rect,
                                            minimumA: minimumA, minimumB: minimumB))
            layout(a, in: aRect, style: style, scale: scale, minimums: minimums, cursor: &cursor, intoPanes: &panes, dividers: &dividers)
            layout(b, in: bRect, style: style, scale: scale, minimums: minimums, cursor: &cursor, intoPanes: &panes, dividers: &dividers)
        }
    }

    /// Smallest size `node` can take with every pane at least
    /// `style.minimumPaneSize`: a same-axis chain adds its children and
    /// dividers, a perpendicular split takes the larger child.
    public static func minimumSize(of node: SplitNode, style: LayoutStyle) -> CGSize {
        switch node {
        case .leaf:
            return style.minimumPaneSize
        case let .split(_, axis, _, a, b):
            return combine(minimumSize(of: a, style: style), minimumSize(of: b, style: style), axis: axis,
                           divider: style.dividerThickness(for: axis))
        }
    }

    /// Extent of child `a`: `ratio` of the available space, clamped so `a`
    /// keeps `minimumA` and `b` keeps `minimumB`. When both cannot fit (a
    /// tree deeper than its container, built by another client), space is
    /// shared in proportion to the minimums, so every pane shrinks evenly
    /// and none collapses to zero. Pixel-rounded.
    static func firstExtent(ratio: Double, available: CGFloat, minimumA: CGFloat, minimumB: CGFloat, scale: CGFloat) -> CGFloat {
        var value = available * CGFloat(ratio)
        if available >= minimumA + minimumB {
            value = min(max(value, minimumA), available - minimumB)
            // Rounding must not take a pixel from either minimum.
            let rounded = roundToPixel(value, scale: scale)
            if rounded < minimumA { return ceilToPixel(minimumA, scale: scale) }
            if available - rounded < minimumB { return floorToPixel(available - minimumB, scale: scale) }
            return rounded
        } else if minimumA + minimumB > 0 {
            value = available * minimumA / (minimumA + minimumB)
        }
        return roundToPixel(min(max(0, value), available), scale: scale)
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
        let start = axis == .horizontal ? container.minX : container.minY
        let extent = axis == .horizontal ? container.width : container.height
        let available = extent - style.dividerThickness(for: axis)
        guard available > 0 else { return 0.5 }
        let leaf = style.minimumPaneSize.extent(along: axis)
        let minA = minimumA ?? leaf, minB = minimumB ?? leaf
        var aExtent = pointer - grabOffset - start
        if available >= minA + minB {
            aExtent = min(max(aExtent, minA), available - minB)
        }
        var bestSnapRatio: Double?
        var bestSnapDistance = CGFloat.infinity
        for candidate in snaps {
            let at = CGFloat(candidate) * available
            let distance = abs(at - aExtent)
            if distance <= snapDistance, at >= minA, available - at >= minB, distance < bestSnapDistance {
                bestSnapDistance = distance
                bestSnapRatio = candidate
            }
        }
        let ratio = bestSnapRatio ?? Double(aExtent / available)
        return min(max(ratio, SplitRatio.range.lowerBound), SplitRatio.range.upperBound)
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
