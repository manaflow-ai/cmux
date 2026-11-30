public import CoreGraphics

/// Option-dragging a split divider in a scrolling column (resize-modifiers.md): the column grows or
/// shrinks by the pointer's travel and the columns after it move along (the strip scrolls), so the
/// panes before the divider's leading side and after it keep their widths. Only the pane on the
/// divider's leading side changes, like dragging the trailing edge of that one pane.
///
/// Built from the drag's start; ``targets(delta:)`` is pure, so every frame derives from the start
/// and nothing drifts. The math runs in cmux-layout-reducer (`split_geometry.rs`, ops
/// `layout_geometry_push_resize` and `layout_geometry_push_targets`).
public nonisolated struct PushResize: Codable, Hashable, Sendable {
    /// A horizontal split on the path from the column's tree root to the dragged divider, with its
    /// leading child's extent and its room at the start.
    public struct Ancestor: Codable, Hashable, Sendable {
        public var split: SplitID
        public var leading: CGFloat
        public var available: CGFloat
        /// The dragged divider is this split, or lies in its leading child: the leading child grows.
        public var growsLeading: Bool
    }

    public var column: ColumnID
    /// The column's width in points at the start.
    public var columnWidth: CGFloat
    /// Ancestors, the dragged split last.
    public var ancestors: [Ancestor]
    /// How far the divider may move left: its leading child keeps its minimum.
    public var minimumDelta: CGFloat
    /// How far it may move right: the column stays within the widest share.
    public var maximumDelta: CGFloat
    public var viewport: CGFloat
    public var gap: CGFloat

    /// Plans a push for `split` in `column`, or nil when the divider does not split across the
    /// strip (a vertical divider) or the column is docked.
    public init?(split: SplitID, column: LayoutColumn, columnWidth: CGFloat, dividers: [DividerGeometry], viewport: CGFloat,
                 gap: CGFloat, dividerThickness: CGFloat) {
        struct Divider: Encodable { var id: SplitID, frame, container: SplitWire.Rect, minimumA: Double }
        struct Request: Encodable {
            var split: SplitID, column: ColumnID, docked: Bool, trees: [SplitNode], columnWidth: Double, dividers: [Divider]
            var viewport, gap, dividerThickness: Double
        }
        let request = Request(split: split, column: column.id, docked: column.dock != nil, trees: column.trees,
                              columnWidth: Double(columnWidth),
                              dividers: dividers.map { Divider(id: $0.id, frame: SplitWire.Rect($0.frame),
                                                               container: SplitWire.Rect($0.container), minimumA: Double($0.minimumA)) },
                              viewport: Double(viewport), gap: Double(gap), dividerThickness: Double(dividerThickness))
        guard let start: PushResize? = LayoutRules.call("layout_geometry_push_resize", request), let start else { return nil }
        self = start
    }

    /// The column's width and every ancestor's ratio with the divider `delta` points from its start.
    public func targets(delta: CGFloat) -> [DividerDragValue] {
        struct Request: Encodable { var push: PushResize, delta: Double }
        struct Ratio: Decodable { var split: SplitID, ratio: Double }
        struct Width: Decodable { var column: ColumnID, width: Double }
        struct Value: Decodable { var ratio: Ratio?, width: Width? }
        let values: [Value]? = LayoutRules.call("layout_geometry_push_targets", Request(push: self, delta: Double(delta)))
        return (values ?? []).compactMap { value in
            if let ratio = value.ratio { return .ratio(ratio.split, ratio.ratio) }
            return value.width.map { .width($0.column, $0.width) }
        }
    }
}
