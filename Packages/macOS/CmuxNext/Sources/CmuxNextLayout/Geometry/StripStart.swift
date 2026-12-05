public import CoreGraphics

/// The scrolling columns of a strip when a column-edge drag began, for the modifier modes
/// (resize-modifiers.md): Option trades width with the next column, Command gives every column the
/// dragged one's width. Pure, so each frame derives from the start.
public nonisolated struct StripStart: Hashable, Sendable {
    public struct Column: Hashable, Sendable {
        public var id: ColumnID
        /// Width share at the start.
        public var width: Double
        /// Narrowest width in points that keeps every pane at its minimum.
        public var minimum: CGFloat

        public init(id: ColumnID, width: Double, minimum: CGFloat) {
            self.id = id
            self.width = width
            self.minimum = minimum
        }
    }

    /// Scrolling columns left to right.
    public var columns: [Column]
    public var viewport: CGFloat
    public var gap: CGFloat

    public init(columns: [Column], viewport: CGFloat, gap: CGFloat) {
        self.columns = columns
        self.viewport = viewport
        self.gap = gap
    }

    func points(_ fraction: Double) -> CGFloat {
        ColumnStripGeometry.pixelWidth(fraction: fraction, viewportWidth: viewport, gap: gap)
    }

    func fraction(_ points: CGFloat) -> Double {
        ColumnStripGeometry.fraction(forPixelWidth: points, viewportWidth: viewport, gap: gap)
    }

    /// The column after `column`, if any: the one Option trades with.
    public func next(after column: ColumnID) -> Column? {
        guard let index = columns.firstIndex(where: { $0.id == column }), index + 1 < columns.count else { return nil }
        return columns[index + 1]
    }

    /// Option: `column` takes `width`, and the next column gives up (or takes back) the same points,
    /// within its minimum and the widest share, so the columns after them stay where they are.
    /// Without a next column, only `column` changes.
    public func trading(_ column: ColumnID, to width: Double) -> [DividerDragValue] {
        guard let start = columns.first(where: { $0.id == column }), let next = next(after: column) else {
            return [.width(column, width)]
        }
        let widest = points(ColumnWidthPreset.widthRange.upperBound)
        var delta = points(width) - points(start.width)
        let nextStart = points(next.width)
        delta = min(delta, nextStart - max(next.minimum, points(ColumnWidthPreset.widthRange.lowerBound)))
        delta = max(delta, nextStart - widest)
        // `column` stays within the widest share too (the model clamps it there): past it, the next column would
        // give up points `column` never takes.
        delta = min(delta, widest - points(start.width))
        return [.width(column, fraction(points(start.width) + delta)), .width(next.id, fraction(nextStart - delta))]
    }

    /// A plain drag (and a double-click's preset): `column` takes `width`, and the strip never ends short of the
    /// screen (Lawrence 2026-12-03: "non ideal behavior: being able to resize columns so it takes up less than full
    /// width of screen"). While the shares still sum to the whole strip or more, only `column` changes, and a strip
    /// wider than the screen scrolls as before. Past that, the next column takes the room `column` gives up, so the
    /// edge moves like a split's divider and the columns after them stay where they are; the last column, with no
    /// next one, stops narrowing where its edge reaches the window's edge. Every share counts as the strip shows it
    /// (``shownWidths()``), so widths that ended short before the drag move no edge the drag does not touch.
    public func filling(_ column: ColumnID, to width: Double) -> [DividerDragValue] {
        guard let index = columns.firstIndex(where: { $0.id == column }) else { return [.width(column, width)] }
        let shown = shownWidths()
        let others = shown.indices.reduce(0.0) { $1 == index ? $0 : $0 + shown[$1] }
        // The dragged column shows no narrower than its panes' minimum width either.
        let short = 1 - (max(width, fraction(columns[index].minimum)) + others)
        let range = ColumnWidthPreset.widthRange
        var values: [DividerDragValue]
        var set: Set<Int> = [index]
        if short <= Self.fillTolerance {
            values = [.width(column, width)]
        } else if index + 1 == columns.count {
            values = [.width(column, min(max(1 - others, range.lowerBound), range.upperBound))]
        } else {
            let next = shown[index + 1]
            let grown = min(next + short, range.upperBound)
            // A next column at the widest share takes no more: `column` stops narrowing there.
            let kept = max(width, 1 - (others - next + grown))
            values = [.width(column, kept), .width(columns[index + 1].id, grown)]
            set.insert(index + 1)
        }
        // The last column keeps the width it shows: stored shares that ended short leave it wider on screen.
        if let last = columns.indices.last, !set.contains(last), shown[last] - columns[last].width > Self.fillTolerance {
            values.append(.width(columns[last].id, shown[last]))
        }
        return values
    }

    /// Each column's share as the strip shows it (`ColumnStripGeometry.frames`): never under its minimum, and the last
    /// one widened to the window's edge when the shares end short of it.
    public func shownWidths() -> [Double] {
        var widths = columns.map { max($0.width, fraction($0.minimum)) }
        let short = 1 - widths.reduce(0, +)
        if short > Self.fillTolerance, let last = widths.indices.last { widths[last] += short }
        return widths
    }

    /// A double-click on `column`'s edge: the first preset after `width`, in the cycle's order, whose fill
    /// (``filling(_:to:)``) moves an edge on screen. Presets the fill turns back into what the strip shows now are
    /// skipped, and nil when none moves one (a lone column is always full width), so the click sends nothing.
    public func nextPreset(_ column: ColumnID, after width: Double) -> [DividerDragValue]? {
        let shown = Dictionary(uniqueKeysWithValues: zip(columns, shownWidths()).map { ($0.0.id, ($0.1, $0.0.minimum)) })
        var preset = width
        for _ in ColumnWidthPreset.allCases {
            preset = ColumnWidthPreset.next(after: preset).rawValue
            let values = filling(column, to: preset)
            let moves = values.contains { value in
                guard case let .width(id, width) = value, let (now, minimum) = shown[id] else { return true }
                return abs(max(width, fraction(minimum)) - now) > Self.fillTolerance
            }
            if moves { return values }
        }
        return nil
    }

    /// Shares that sum within this of the whole strip fill it: the daemon keeps widths as `f32`, and the strip's
    /// frames cut the rest (`ColumnStripGeometry.frames`).
    static let fillTolerance = 1e-4

    /// Command: every scrolling column takes `width`, widened to the share the widest minimum needs and to an equal
    /// share of the strip, so the columns never end short of the screen.
    public func uniform(_ width: Double) -> [DividerDragValue] {
        let floor = columns.map { fraction($0.minimum) }.max() ?? width
        let even = columns.isEmpty ? width : 1 / Double(columns.count)
        let shared = max(width, floor, even)
        return columns.map { .width($0.id, shared) }
    }
}
