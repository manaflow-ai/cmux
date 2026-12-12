import AppKit
import CmuxNextDesign

/// Vertical row scrolling (plans/cmux-next/rows.md, Viewport). Each column
/// whose rows overflow keeps its own `RowScroll`: the column scroll reducer
/// fed the column's rows as a strip on the vertical axis, so reveal,
/// camera anchor, snapping and focus-after-scroll are the column scroll
/// rules transposed (V1, V2). Offsets are client view state, never sent.
extension ScreenContentView {
    /// The presented non-zero vertical offset of each scrolling row column.
    var rowOffsets: [ColumnID: CGFloat] {
        rowScrolls.compactMapValues { $0.state.spring.value == 0 ? nil : $0.state.spring.value }
    }

    func rowOffset(of pane: PaneID) -> CGFloat {
        baseGeometry.rowColumnOfPane[pane].flatMap { rowScrolls[$0]?.state.spring.value } ?? 0
    }

    func restRowOffset(of pane: PaneID) -> CGFloat {
        guard let column = baseGeometry.rowColumnOfPane[pane], let state = rowScrolls[column]?.state else { return 0 }
        return state.isGestureActive ? state.spring.value : state.spring.target
    }

    func rowOffset(of kind: DividerHandleView.Kind) -> CGFloat {
        let column: ColumnID? = switch kind {
        case let .split(id): baseGeometry.rowColumnOfSplit[id]
        case let .rowEdge(id, _): id
        case .columnEdge: nil
        }
        return column.flatMap { rowScrolls[$0]?.state.spring.value } ?? 0
    }

    var rowsMoving: Bool {
        rowScrolls.values.map(\.state).contains { !$0.isGestureActive && ($0.spring.value != $0.spring.target || $0.spring.velocity != 0) }
    }

    /// Feeds every row column the current rows and focus (called with each
    /// `syncScroll`). A column that stops overflowing drops its offset.
    /// `glides`: its rows glide from where they show to their places (a row height changed so that they fit). False for
    /// a structural change: a close that leaves the rest fitting the column is one commit, and its rows are at their
    /// places in the frame that shows it, never on their way beside the ground of the row that left.
    /// Returns true if a spring needs frames.
    @discardableResult
    func syncRows(focused: PaneID?, source: ColumnFocusSource, animated: Bool, glides: Bool, reveals: Bool) -> Bool {
        var needsFrames = false
        let implicitID = ColumnID("implicit:\(screenID.rawValue)")
        if case let .splits(root) = layout {
            if !zoomed, bounds.width > 0, bounds.height > 0 {
                for id in Array(rowScrolls.keys) where id != implicitID { rowScrolls[id] = nil }
                var scroll = rowScrolls[implicitID] ?? RowScroll()
                if scroll.state.isGestureActive { scroll = RowScroll() }
                let strip = scroll.singleRowStrip(frame: CGRect(origin: .zero, size: bounds.size), panes: root.panes, paneFrames: baseGeometry.panes, gap: context.style.stripGap)
                _ = scroll.state.reduce(.sync(strip, focused: focused, source: source, animated: false, reveals: false))
                scroll.state.spring.snap(to: 0)
                rowScrolls[implicitID] = scroll
            } else {
                rowScrolls.removeAll()
            }
            refreshRowShift()
            return false
        }
        let liveIDs = Set(layout.columns.map(\.id))
        var departed = rowScrolls.keys.filter { !liveIDs.contains($0) && $0 != implicitID }
        for column in layout.columns where rowScrolls[column.id] == nil {
            let targetPanes = Set(column.root.panes)
            if let index = departed.firstIndex(where: { rowScrolls[$0]?.panes == targetPanes }),
               let carried = rowScrolls.removeValue(forKey: departed.remove(at: index)) {
                rowScrolls[column.id] = carried
            } else if let implicit = rowScrolls[implicitID], !implicit.panes.isEmpty, implicit.panes.isSubset(of: targetPanes) {
                rowScrolls[column.id] = rowScrolls.removeValue(forKey: implicitID)
            }
        }
        for id in Array(rowScrolls.keys) where !liveIDs.contains(id) { rowScrolls[id] = nil }
        let scrolling = baseGeometry.rowStacks.filter { $0.value.scrolls }
        for column in layout.columns {
            let id = column.id
            if let stack = scrolling[id] {
                var scroll = rowScrolls[id] ?? RowScroll()
                let strip = scroll.strip(rows: stack, column: column, panes: baseGeometry.panes)
                let effects = scroll.state.reduce(.sync(strip, focused: focused, source: source, animated: animated, reveals: reveals))
                rowScrolls[id] = scroll
                if effects.needsFrames { needsFrames = true }
            } else {
                if animated, glides, rowScrolls[id] != nil { carryRowOffset(of: id) }
                if let stack = baseGeometry.rowStacks[id], stack.frame.height > 0 {
                    var scroll = rowScrolls[id] ?? RowScroll()
                    if scroll.state.isGestureActive { scroll = RowScroll() }
                    let strip = scroll.strip(rows: stack, column: column, panes: baseGeometry.panes)
                    _ = scroll.state.reduce(.sync(strip, focused: focused, source: source, animated: false, reveals: false))
                    scroll.state.spring.snap(to: 0)
                    rowScrolls[id] = scroll
                } else if let frame = baseGeometry.columns[id] ?? baseGeometry.dock.first(where: { $0.column == id })?.frame,
                          frame.height > 0 {
                    var scroll = rowScrolls[id] ?? RowScroll()
                    if scroll.state.isGestureActive { scroll = RowScroll() }
                    let strip = scroll.singleRowStrip(frame: frame, panes: column.root.panes, paneFrames: baseGeometry.panes, gap: context.style.stripGap)
                    _ = scroll.state.reduce(.sync(strip, focused: focused, source: source, animated: false, reveals: false))
                    scroll.state.spring.snap(to: 0)
                    rowScrolls[id] = scroll
                } else {
                    rowScrolls[id] = nil
                }
            }
        }
        refreshRowShift()
        return needsFrames
    }

    /// A row column that stops scrolling drops its offset: its pane and divider springs start where
    /// they show at that offset, so a change of row heights glides instead of jumping by it.
    private func carryRowOffset(of id: ColumnID) {
        guard let offset = rowScrolls[id]?.state.spring.value, abs(offset) > 0.25,
              let column = layout.columns.first(where: { $0.id == id }) else { return }
        let splits = Set(column.trees.flatMap(\.splits))
        for pane in column.trees.flatMap(\.panes) { paneFrames[pane]?.y.value -= offset }
        for kind in Array(dividerFrames.keys) {
            let inColumn: Bool = switch kind {
            case let .split(split): splits.contains(split)
            case let .rowEdge(edge, _): edge == id
            case .columnEdge: false
            }
            if inColumn { dividerFrames[kind]?.y.value -= offset }
        }
    }

    /// Steps the row springs on `spring` (the scroll spring); true while one moves.
    func stepRows(_ dt: Double, spring: SpringParameters) -> Bool {
        var moving = false, changed = false
        for id in Array(rowScrolls.keys) where rowScrolls[id]?.state.isGestureActive == false {
            let before = rowScrolls[id]?.state.spring.value
            if rowScrolls[id]?.state.spring.advance(dt, parameters: spring, epsilon: 0.25) == true { moving = true }
            if rowScrolls[id]?.state.spring.value != before { changed = true }
        }
        if moving || changed { refreshRowShift() }
        return moving
    }

    /// Recomputes what hit testing reads from the presented row and scroll area offsets.
    func refreshRowShift() {
        geometry = baseGeometry.shiftingAreas(areaOffsets).shiftingRows(rowOffsets)
    }

    // MARK: Input (V5)

    /// The row column a vertical scroll at `localPoint` scrolls: one whose
    /// rows overflow, with the pointer over its gaps between rows, or
    /// anywhere in it while the row scroll modifier (Command) is held.
    /// Nil while rows are off (O2) or for a vertical scroll over a pane,
    /// which stays the terminal's.
    func rowScrollColumn(at localPoint: NSPoint, modifierHeld: Bool) -> ColumnID? {
        guard context.style.rowsEnabled else { return nil }
        for (id, stack) in baseGeometry.rowStacks where stack.scrolls && rowScrolls[id] != nil {
            let fixed = geometry.dock.contains { $0.column == id }
            let window = stack.frame.offsetBy(dx: fixed ? 0 : stripShift, dy: 0)
            guard window.contains(localPoint) else { continue }
            if fixed == false, !uncoveredRect.contains(localPoint) { continue }
            if modifierHeld { return id }
            let overPane = baseGeometry.rowColumnOfPane.contains { pane, column in
                column == id && (baseGeometry.panes[pane].map { displayedRect($0, pane: pane).contains(localPoint) } ?? false)
            }
            return overPane ? nil : id
        }
        return nil
    }

    func beginRowScroll(_ column: ColumnID) {
        rowScrolls[column]?.state.reduce(.gestureBegan)
    }

    /// A trackpad delta (points; positive moves content down, as AppKit
    /// reports it).
    func rowScroll(_ column: ColumnID, deltaY: CGFloat, timestamp: TimeInterval) {
        rowScrolls[column]?.state.reduce(.gestureChanged(deltaX: deltaY, time: timestamp))
        refreshRowShift()
        applyPresentation()
    }

    @discardableResult
    func endRowScroll(_ column: ColumnID, timestamp: TimeInterval) -> Bool {
        guard let scroll = rowScrolls[column] else { return false }
        let effects = scroll.state.reduce(.gestureEnded(time: timestamp, animated: !context.reduceMotion))
        return applyRow(effects)
    }

    /// One mouse wheel notch on the vertical axis.
    @discardableResult
    func discreteRowScroll(_ column: ColumnID, direction: Int) -> Bool {
        guard let scroll = rowScrolls[column] else { return false }
        let effects = scroll.state.reduce(.wheel(direction: direction, animated: !context.reduceMotion))
        return applyRow(effects)
    }

    private func applyRow(_ effects: ColumnScrollEffects) -> Bool {
        refreshRowShift()
        applyPresentation()
        if let pane = effects.focus { context.model.focus(pane, source: .scroll) }
        return effects.needsFrames
    }
}
