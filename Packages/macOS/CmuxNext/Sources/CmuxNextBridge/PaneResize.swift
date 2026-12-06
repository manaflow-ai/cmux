public import CmuxNextLayout

/// Keyboard pane resizing and column navigation over one screen's layout.
///
/// One rule (plans/cmux-next/pane-keys.md, "One edge", 2026-12-04): Resize Pane Left / Right / Up / Down
/// (Ctrl-Shift-H / L / K / J, Ctrl-Cmd arrows) moves the focused pane's edge on the arrow's side outward, one step,
/// whatever that edge is: a split divider, a strip column's edge, a row edge, a dock's inner edge. The focused pane
/// grows; the pane across that edge shrinks; every other pane keeps its size (``ShownResizeRange/ratiosKeepingOtherPanes``).
/// So the rightmost pane of a split inside a column widens the column, and the split's divider stays where it is
/// (Lawrence 2026-12-04: "perhaps if you are on the right most one or left most one, we should make it resize the split
/// and the column at the same time, with same logic extrapolated to rows").
/// - The window's own edge on the arrow's side: the pane's other edge moves, in the arrow's direction (the pane gets
///   smaller), as a divider does in tmux and Ghostty's `resize_split`. So every press moves an edge the way its arrow
///   points, and on two panes the opposite key is the press back, on either pane. (2026-12-04 to 2026-12-05, #74432 in
///   mega-1205, the pane grew across its other edge there, so that edge moved against the arrow: H on the left pane of a
///   split moved its divider right, the same as L; Lawrence 2026-12-05: "ctrl shift hjkl behavior in this build feels
///   weird".)
/// - A free edge, with no pane across it (a lone strip column's open end, an overlay dock's inner edge), moves out on
///   its own key and follows the arrow from the window's edge: Ctrl-Shift-H narrows a lone column, as before.
/// - A docked side dock is the pane across a lone column's end, and a top or bottom dock across the strip's top or
///   bottom: the column beside it shrinks it. Beside more columns the strip's end is a wall (a dock's width would
///   rescale every column, as strip widths are shares of the strip).
/// - An edge at its limit refuses the press: no other edge moves instead.
/// History: 2026-11-08 every key grew (L, J) or shrank (H, K) the pane, so H on the right pane of a split moved its
/// divider right; 2026-11-11 to 2026-12-03 a split's divider and a row edge followed the arrow and a strip column grew on
/// L and shrank on H, so L on the rightmost pane of a split inside a column shrank that pane ("i do cmd ctrl l and it
/// gets smaller which feels unintuitive"). A press steps from the size the screen shows and stops at the size it can
/// show (`shown`): one equal step, the part step that reaches a pane's minimum or the edge of the strip the window shows,
/// or no change at all; never a model change that moves nothing.
public nonisolated enum PaneResize {
    public enum Change: Equatable, Sendable {
        case splitRatio(LayoutSplitID, Double)
        case columnWidth(LayoutColumnID, Double)
        /// Two neighbor strip columns, left then right, trade width across the divider between them.
        case columnTrade(LayoutColumnID, Double, LayoutColumnID, Double)
        /// Every row height of a rows-v1 column (permille), one row edge moved.
        case rowHeights(LayoutColumnID, [RowHeight])
    }

    /// Default keyboard step: 5% of the split or of the viewport width.
    public static let step = 0.05

    /// What one side of the focused pane offers a press.
    enum Edge {
        /// This change moves the edge outward: the pane grows.
        case moves(Change)
        /// An edge that cannot move that way (at its limit): the press is refused.
        case stops
        /// The window's own edge: nothing to move on this side.
        case wall
        /// An edge with no pane across it: a lone strip column's open end, an overlay dock's inner edge. The container
        /// grows across it on its own key and narrows across it from the window's edge.
        case free(LayoutColumn)
    }

    /// The change one press makes. `shown`: the sizes the screen can show (``ShownResizeRange``).
    public static func change(for pane: LayoutPaneID, direction: LayoutDirection, in layout: ScreenLayout,
                              shown: ShownResizeRange? = nil, step: Double = PaneResize.step) -> Change? {
        let parts = DockStripGeometry.docks(layout.columns)
        switch edge(of: pane, on: direction, in: layout, parts: parts, shown: shown, step: step) {
        case .moves(let change): return change
        case .stops: return nil
        case .free(let column):
            if let change = width(of: column, by: step, parts: parts, shown: shown) { return change }
            // A free end already as wide as the screen shows it is the window's edge.
            return otherEdgeFollowingTheArrow(of: pane, from: direction, in: layout, parts: parts, shown: shown, step: step)
        case .wall:
            return otherEdgeFollowingTheArrow(of: pane, from: direction, in: layout, parts: parts, shown: shown, step: step)
        }
    }

    /// The press toward the window's edge: the pane's other edge moves in the arrow's direction, inward (the edge's
    /// outward step made negative), and the pane gets smaller. A free other edge follows the arrow the same way.
    private static func otherEdgeFollowingTheArrow(of pane: LayoutPaneID, from direction: LayoutDirection, in layout: ScreenLayout,
                                                   parts: DockStripGeometry.Parts, shown: ShownResizeRange?, step: Double) -> Change? {
        switch edge(of: pane, on: direction.opposite, in: layout, parts: parts, shown: shown, step: -step) {
        case .moves(let change): change
        case .free(let column): width(of: column, by: -step, parts: parts, shown: shown)
        case .stops, .wall: nil
        }
    }

    /// The pane's edge on `side` and what moves it outward by `step` (inward for a negative `step`).
    static func edge(of pane: LayoutPaneID, on side: LayoutDirection, in layout: ScreenLayout, parts: DockStripGeometry.Parts,
                     shown: ShownResizeRange?, step: Double) -> Edge {
        let axis = side.axis
        // Outward along the axis: right and down are positive.
        let out = side.isTrailing ? step : -step
        let tree: SplitNode?
        switch layout {
        case .splits(let root): tree = root
        case .columns: tree = layout.column(containing: pane)?.tree(containing: pane)
        }
        // A split divider on that side, the nearest one.
        if let tree, let (split, ratio) = splitBeside(pane, on: side, in: tree) {
            return stepped(ratio, by: out, within: SplitRatio.range, shown: shown?.ratio(of: split)).map { .moves(.splitRatio(split, $0)) } ?? .stops
        }
        guard case .columns = layout, let column = layout.column(containing: pane) else { return .wall }
        let strip = parts.scrolling
        let index = strip.firstIndex { $0.id == column.id }
        // A screen whose only column is a dock shows it full width whatever its width (`DockStripGeometry.docks`): no
        // horizontal press moves it (its rows still do).
        if axis == .horizontal, let index, strip.count == 1, strip[index].dock != nil { return .stops }
        // Rows (rows-v1) read as stacked splits: the row edge on that side, when there is a row across it.
        if axis == .vertical, column.hasRows, column.dock?.edge.isBand != true,
           let row = column.rows.firstIndex(where: { $0.root.contains(pane) }),
           column.rows.indices.contains(side == .down ? row + 1 : row - 1) {
            let upper = side == .down ? row : row - 1
            return shown?.rowHeights(movingEdgeBelow: upper, in: column, by: out).map { .moves(.rowHeights(column.id, $0)) } ?? .stops
        }
        // A placed dock: its inner edge grows it (a docked dock trades with the strip; an overlay one has the strip under
        // it, nothing across); its outer edge is the window's.
        if index == nil, let dock = column.dock, [parts.left, parts.right, parts.top, parts.bottom].contains(where: { $0?.id == column.id }) {
            guard side == dock.edge.innerSide else { return .wall }
            if !dock.edge.isBand, dock.mode == .overlay { return .free(column) }
            return width(of: column, by: step, parts: parts, shown: shown).map(Edge.moves) ?? .stops
        }
        if axis == .vertical {
            // The strip's top or bottom: a top or bottom dock across it shrinks.
            guard index != nil, let band = side == .up ? parts.top : parts.bottom else { return .wall }
            return width(of: band, by: -step, parts: parts, shown: shown).map(Edge.moves) ?? .stops
        }
        guard let index else { return .wall }
        let neighbor = side == .right ? index + 1 : index - 1
        if strip.indices.contains(neighbor) {
            let (left, right) = side == .right ? (strip[index], strip[neighbor]) : (strip[neighbor], strip[index])
            return trade(left, right, by: out, in: layout, strip: strip, shown: shown).map(Edge.moves) ?? .stops
        }
        guard strip.count == 1 else { return .wall }
        // A lone column narrower than the strip has nothing across its right end: it widens into the empty area. (Narrower
        // whatever the step's sign: a full-width column's end beside a docked dock is the dock's edge, below.)
        if side == .right, width(of: column, by: abs(step), parts: parts, shown: shown) != nil { return .free(column) }
        // A lone column's end at a docked side dock: the dock shrinks. (Beside more columns, the dock's width would
        // rescale every column, as strip widths are shares of the strip: there the strip's end is a wall.)
        if let dock = side == .right ? parts.right : parts.left, dock.dock?.mode == .docked {
            return width(of: dock, by: -step, parts: parts, shown: shown).map(Edge.moves) ?? .stops
        }
        return side == .right ? .free(column) : .wall
    }

    /// The divider between neighbor strip columns `left` and `right` moved right by `delta`: `left` takes what `right`
    /// gives, or gives what it takes. A column at its widest share beside the last column (a full-width screen) has no
    /// width to take, so the last column narrows on its own instead: the strip keeps it at the window's right edge, so
    /// its left edge, the divider a person sees, still moves right (the camera moves).
    private static func trade(_ left: LayoutColumn, _ right: LayoutColumn, by delta: Double, in layout: ScreenLayout,
                              strip: [LayoutColumn], shown: ShownResizeRange?) -> Change? {
        guard let shown else { return nil }
        if let widths = shown.trade(left, right, by: delta, in: layout) {
            return .columnTrade(left.id, widths.left, right.id, widths.right)
        }
        // Only where the window shows the last column: narrowing one past the window's edge moves nothing.
        let range = ColumnWidthPreset.widthRange
        guard delta > 0, right.id == strip.last?.id, shown.shows(right.id),
              stepped(left.width, by: delta, within: range, shown: shown.width(of: left)) == nil else { return nil }
        return stepped(right.width, by: -delta, within: range, shown: shown.width(of: right)).map { .columnWidth(right.id, $0) }
    }

    /// `column` (a strip column, a side dock or a band) made `delta` wider or taller, inside the sizes it shows.
    private static func width(of column: LayoutColumn, by delta: Double, parts: DockStripGeometry.Parts,
                              shown: ShownResizeRange?) -> Change? {
        let range = ColumnWidthPreset.widthRange
        let limit: ClosedRange<Double>?
        if column.dock?.edge.isBand == true, parts.top?.id == column.id || parts.bottom?.id == column.id {
            // A band's extent is its height, inside the heights it shows.
            limit = shown?.bandHeight(of: column)
        } else if parts.left?.id == column.id || parts.right?.id == column.id {
            limit = shown?.dockWidth(of: column)
        } else {
            limit = shown?.width(of: column)
        }
        return stepped(column.width, by: delta, within: range, shown: limit).map { .columnWidth(column.id, $0) }
    }

    /// `value` moved by `delta` inside `range` cut to `shown`, from where the screen shows it: a value past what the
    /// screen can show (set before, or by another client) counts as the shown limit, so the press back is a whole
    /// step. Nil when the press would change nothing on screen.
    static func stepped(_ value: Double, by delta: Double, within range: ClosedRange<Double>, shown: ClosedRange<Double>?) -> Double? {
        var lower = range.lowerBound, upper = range.upperBound
        if let shown, shown.lowerBound <= upper, shown.upperBound >= lower {
            (lower, upper) = (max(lower, shown.lowerBound), min(upper, shown.upperBound))
        }
        let current = min(max(value, lower), upper)
        let next = min(max(current + delta, lower), upper)
        return abs(next - current) < 1e-9 ? nil : next
    }

    /// One keyboard resize press on `pane` (`resizePane*`): the change ``change(for:direction:in:shown:step:)`` makes,
    /// inside what `view` shows, written to `model`. False when nothing can move that way (the caller refuses
    /// quietly); true for a pane on no screen (nothing to say).
    @MainActor
    public static func press(_ pane: LayoutPaneID, _ direction: LayoutDirection, model: LayoutModel, view: LayoutRootView) -> Bool {
        guard let screen = model.screen(containing: pane) else { return true }
        let shown = view.shownResizeRange(ofScreenContaining: pane)
        guard let change = change(for: pane, direction: direction, in: screen.layout, shown: shown) else {
            return false
        }
        // A split ratio, a width or a trade is one change, all or nothing (`EndedValues`), with the ratios that keep
        // every other pane at its size: refused before anything moves when the app cannot send all of it now (a column
        // the daemon has not made yet).
        let values = Self.values(for: change, direction: direction, in: screen.layout, shown: shown).map { EndedValues($0) }
        if let values, !values.canSend(in: model) { return false }
        // Every pane of the screen is on the key hold through the spring (its content follows it in every frame; a
        // terminal's or a browser's producer hears the hold, `PaneContentAreaView`); a trade keeps its left column (and the camera) in place, so only the divider between them moves.
        if case .columnTrade(let left, _, _, _) = change {
            view.keyboardResizeWillChange(screenContaining: pane, keeping: left)
        } else {
            view.keyboardResizeWillChange(screenContaining: pane)
        }
        var sent = true
        if let values {
            sent = values.send(in: model)
        } else if case .rowHeights(let column, let heights) = change {
            model.setRowHeights(column, heights: heights, fit: heights.reduce(0) { $0 + $1.height } == 1000)
        }
        // The spring gets its targets in the key's own turn, so the very next display frame moves (never one that ran
        // before the layout's observation turn), and that frame tick is the press's one layout: the key's turn presents
        // nothing and sizes no content (FRAME OWNER S1B; each terminal's final grid goes in that tick).
        view.syncWithModelForNextFrame()
        view.keyboardResizeDidChange(screenContaining: pane)
        return sent
    }

    /// What one press sends for `change` (made by a press of `direction`): its own ratio or widths, with the split
    /// ratios that keep every other pane at the size it shows (``ShownResizeRange/ratiosKeepingOtherPanes(after:in:axis:)``).
    /// Nil for a row change, which the model sets on its own (`LayoutModel.setRowHeights`).
    public static func values(for change: Change, direction: LayoutDirection, in layout: ScreenLayout,
                              shown: ShownResizeRange?) -> [DividerDragValue]? {
        let moved: [DividerDragValue]
        switch change {
        case .splitRatio(let split, let ratio): moved = [.ratio(split, ratio)]
        case .columnWidth(let column, let width): moved = [.width(column, width)]
        case .columnTrade(let left, let leftWidth, let right, let rightWidth): moved = [.width(left, leftWidth), .width(right, rightWidth)]
        case .rowHeights: return nil
        }
        guard let shown, !movesTheCamera(change, in: layout) else { return moved }
        return moved + shown.ratiosKeepingOtherPanes(after: moved, in: layout, axis: direction.axis)
    }

    /// The column before (`forward == false`) or after the pane's column.
    public static func adjacentColumn(of pane: LayoutPaneID, forward: Bool, in layout: ScreenLayout) -> LayoutColumn? {
        // Visual order: a docked column sits at its edge whatever its daemon index.
        let columns = layout.visualColumns
        guard let index = columns.firstIndex(where: { $0.root.contains(pane) }) else { return nil }
        let next = index + (forward ? 1 : -1)
        return columns.indices.contains(next) ? columns[next] : nil
    }

    /// The deepest split whose divider is `pane`'s edge on `side`: along that side's axis, with `pane` before the
    /// divider for Right and Down and after it for Left and Up.
    static func splitBeside(_ pane: LayoutPaneID, on side: LayoutDirection, in node: SplitNode) -> (LayoutSplitID, Double)? {
        guard case let .split(id, nodeAxis, ratio, a, b) = node else { return nil }
        let inA = a.contains(pane)
        guard inA || b.contains(pane) else { return nil }
        if let deeper = splitBeside(pane, on: side, in: inA ? a : b) { return deeper }
        return nodeAxis == side.axis && inA == side.isTrailing ? (id, ratio) : nil
    }

    /// Whether a press's change sizes a strip column on its own beside others, so the strip's camera moves for it: its
    /// panes keep their split ratios (which of its edges a person sees move depends on the camera).
    private static func movesTheCamera(_ change: Change, in layout: ScreenLayout) -> Bool {
        guard case let .columnWidth(id, _) = change else { return false }
        let strip = DockStripGeometry.docks(layout.columns).scrolling
        return strip.count > 1 && strip.contains { $0.id == id }
    }
}

extension LayoutDirection {
    nonisolated var axis: SplitAxis { self == .left || self == .right ? .horizontal : .vertical }
    /// Right and down: the far side along the axis.
    nonisolated var isTrailing: Bool { self == .right || self == .down }
    nonisolated var opposite: LayoutDirection {
        switch self {
        case .left: .right
        case .right: .left
        case .up: .down
        case .down: .up
        }
    }
}

extension DockEdge {
    /// The side of a dock that faces the strip.
    nonisolated var innerSide: LayoutDirection {
        switch self {
        case .left: .right
        case .right: .left
        case .top: .down
        case .bottom: .up
        }
    }
}
