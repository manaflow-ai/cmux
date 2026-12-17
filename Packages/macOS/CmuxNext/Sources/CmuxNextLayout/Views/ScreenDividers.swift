import AppKit

/// Divider surfaces of one screen (cx-ww20), kept out of `ScreenContentView`
/// so the view stays one owner of frames: the hover of its handles, the hit
/// areas and drawn lines the overlay reports, and the column a resize drag
/// anchors the strip on.
@MainActor
struct ScreenDividers {
    let screen: ScreenContentView

    /// Hover is a function of where the pointer is now and where the handles
    /// are now, recomputed whenever either changes (a tracking event, a page
    /// catcher panel's event, every presentation pass including strip and
    /// row scrolls, key-window changes). The topmost visible handle under the
    /// pointer is hovered; every other one is not.
    /// The same handle shows the resize cursor (`ScreenDividerPointer`): a screen that hid under
    /// the pointer gives the cursor back here too. `event` is the pointer event that asked.
    func refreshHover(event: NSEvent? = nil) {
        let pointer = screen.window.flatMap { screen.context.hoverPointer($0) }
        let hovered = hoveredHandle(pointer: pointer)
        for view in screen.dividerViews.values { view.setHovered(view === hovered) }
        screen.dividerPointer.show(hovered, in: screen, pointer: pointer, event: event)
    }

    private func hoveredHandle(pointer: NSPoint?) -> DividerHandleView? {
        // During a drag only the dragged handle shows (its line is the drag's).
        if let drag = screen.activeDrag { return screen.dividerViews[drag.kind] }
        guard !screen.dividerViews.isEmpty, let window = screen.window, !screen.isHiddenOrHasHiddenAncestor,
              let pointer, case let point = screen.convert(pointer, from: nil),
              screen.bounds.intersection(screen.visibleRect).contains(point) else { return nil }
        // A floating pane's card and its resize band are above each divider: a press there is the floating pane's.
        if screen.floatState.cards.values.contains(where: { !$0.isHidden && $0.frame.contains(point) }) { return nil }
        let hit = screen.subviews.reversed().lazy.compactMap { $0 as? DividerHandleView }.first {
            // Where it shows its cursor: not the part under a dock or past its area's window.
            !$0.isHidden && $0.alphaValue > 0.01 && screen.convert($0.cursorRectInBounds, from: $0).contains(point)
        }
        guard let hit, screen.context.hoverReaches(window, pointer: pointer) else { return nil }
        return hit
    }

    /// Divider hit areas on screen, in the screen's coordinates. They take the
    /// mouse but draw only their thin line, so content drawn above the window
    /// (a Chromium page) keeps drawing under them.
    var mouseAreas: [LayoutMouseArea] {
        screen.dividerViews.compactMap { kind, view in
            guard !view.isHidden, view.alphaValue > 0.01 else { return nil }
            let rect = screen.convert(view.cursorRectInBounds, from: view).intersection(screen.bounds)
            guard !rect.isNull, !rect.isEmpty else { return nil }
            return LayoutMouseArea(id: kind.mouseAreaID, rect: rect, resizesColumns: view.axis == .horizontal)
        }.sorted { $0.id < $1.id }
    }

    /// The dividers' currently drawn lines, in the screen's coordinates:
    /// native UI that Chromium pages leave uncovered (they sit in the gap
    /// between panes). A transparent edge handle at rest leaves no hole;
    /// hovering or dragging it makes the line part of the overlay again.
    /// The lines are the ones the screen shows: a divider a layout change took out shows until that change shows
    /// (`ScreenFrameInput.snapDepartedDividers`), so its line stays here until then, and a page beside it does not
    /// cover the line a frame before the divider goes.
    var lineRects: [CGRect] {
        var rects: [CGRect] = []
        func add(_ view: DividerHandleView) {
            guard !view.isHidden, view.alphaValue > 0.01, view.isLineVisible else { return }
            // Cut where its cursor stops too (DividerHandleView `cursorClip`): no hole through a dock.
            let line = view.lineFrameInSuperview.intersection(screen.bounds)
            let shown = view.cursorClip.map { line.intersection($0) } ?? line
            if !shown.isNull, !shown.isEmpty { rects.append(shown) }
        }
        for view in screen.dividerViews.values { add(view) }
        for view in screen.frameInput.snapDepartedDividers { add(view) }
        return rects.sorted { ($0.minX, $0.minY) < ($1.minX, $1.minY) }
    }

    /// The strip column under a resize drag: the camera keeps it in place, so
    /// its leading edge stays and its edge follows the pointer. Nil for a
    /// docked column (it does not scroll) and when no drag runs.
    var dragAnchorColumn: ColumnID? {
        guard let drag = screen.activeDrag, drag.dockEdge == nil else { return nil }
        switch drag.kind {
        case let .columnEdge(column), let .rowEdge(column, _): return column
        case let .split(split):
            return screen.layout.columns.first { column in
                column.root.ratio(of: split) != nil || column.rows.contains { $0.root.ratio(of: split) != nil }
            }?.id
        }
    }
}
