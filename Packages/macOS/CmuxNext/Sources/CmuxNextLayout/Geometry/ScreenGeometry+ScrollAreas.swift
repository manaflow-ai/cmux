public import CoreGraphics

/// Scroll areas in a screen's geometry (plans/cmux-next/scroll-areas-DESIGN.md).
nonisolated extension ScreenGeometry {
    /// `pane`'s frame for directional focus (K1): inside a scroll area, mapped into the area's
    /// window in proportion (``ScrollAreaGeometry/navigationRect(_:)``); else its frame.
    public func navigationRect(of pane: PaneID) -> CGRect? {
        guard let rect = panes[pane] else { return nil }
        guard let id = scrollAreaOfPane[pane], let area = scrollAreas[id] else { return rect }
        return area.navigationRect(rect)
    }

    /// The window of the scroll area holding `pane`, if any (content space).
    public func scrollAreaWindow(of pane: PaneID) -> CGRect? {
        scrollAreaOfPane[pane].flatMap { scrollAreas[$0]?.window }
    }

    /// Lays out one top-level tree (a split screen, a column, a docked column or a row) in
    /// `frame`: as today, or, when it cannot fit and scroll areas are on, at its minimum width
    /// as a scroll area shown through `frame` (G1, G2). Records the area.
    mutating func layoutTree(_ root: SplitNode, in frame: CGRect, style: LayoutStyle, scale: CGFloat) -> SplitLayoutResult {
        guard let overflow = ScrollAreaGeometry.overflow(of: root, in: frame, style: style, scale: scale) else {
            return SplitGeometry.layout(root, in: frame, style: style, scale: scale)
        }
        let result = SplitGeometry.layout(root, in: overflow.content, style: style, scale: scale)
        recordScrollArea(root: root, overflow: overflow, window: frame, paneFrames: result.panes)
        return result
    }

    mutating func layoutTreeIntoSelf(_ root: SplitNode, in frame: CGRect, style: LayoutStyle, scale: CGFloat) {
        guard let overflow = ScrollAreaGeometry.overflow(of: root, in: frame, style: style, scale: scale) else {
            SplitGeometry.layout(root, in: frame, style: style, scale: scale, intoPanes: &panes, dividers: &dividers)
            return
        }
        SplitGeometry.layout(root, in: overflow.content, style: style, scale: scale, intoPanes: &panes, dividers: &dividers)
        recordScrollArea(root: root, overflow: overflow, window: frame, paneFrames: panes)
    }

    private mutating func recordScrollArea(root: SplitNode, overflow: (id: SplitID, content: CGRect), window: CGRect,
                                           paneFrames: [PaneID: CGRect]) {
        let cells = ScrollAreaGeometry.cells(of: root).map { cell in
            let cellPanes = cell.panes
            var frames: [PaneID: CGRect] = [:]
            frames.reserveCapacity(cellPanes.count)
            var union = CGRect.null
            for pane in cellPanes {
                if let rect = paneFrames[pane] {
                    frames[pane] = rect
                    union = union.union(rect)
                }
            }
            return ScrollAreaGeometry.Cell(panes: cellPanes, frame: union, paneFrames: frames)
        }
        let area = ScrollAreaGeometry(id: overflow.id, window: window, contentWidth: overflow.content.width, panes: root.panes,
                                      cells: cells, splits: root.splits)
        scrollAreas[area.id] = area
        for pane in area.panes { scrollAreaOfPane[pane] = area.id }
        for split in area.splits { scrollAreaOfSplit[split] = area.id }
    }

    /// This geometry with each scroll area's panes and dividers moved left by its offset
    /// (`offsets`, content points) and each pane cut to its area's window: what the view shows,
    /// hit-tests and drops on. A pane wholly outside the window keeps a zero-wide rect at the
    /// window's nearer edge, so nothing outside the window resolves to it. Area windows stay.
    public func shiftingAreas(_ offsets: [SplitID: CGFloat]) -> ScreenGeometry {
        guard !scrollAreas.isEmpty else { return self }
        var hasLive = false
        for (key, value) in offsets where value != 0 && scrollAreas[key] != nil {
            hasLive = true
            break
        }
        var shifted = self
        for (pane, id) in scrollAreaOfPane {
            guard let window = scrollAreas[id]?.window, let rect = panes[pane] else { continue }
            let dx = hasLive ? (offsets[id] ?? 0) : 0
            let moved = dx == 0 ? rect : rect.offsetBy(dx: -dx, dy: 0)
            let shown = moved.intersection(window)
            shifted.panes[pane] = shown.isNull || shown.width <= 0
                ? CGRect(x: moved.maxX <= window.minX ? window.minX : window.maxX, y: moved.minY, width: 0, height: moved.height)
                : shown
        }
        guard hasLive else { return shifted }
        for index in shifted.dividers.indices {
            let id = shifted.dividers[index].id
            guard let area = scrollAreaOfSplit[id], let dx = offsets[area], dx != 0, scrollAreas[area] != nil else { continue }
            shifted.dividers[index].frame = shifted.dividers[index].frame.offsetBy(dx: -dx, dy: 0)
            shifted.dividers[index].hitFrame = shifted.dividers[index].hitFrame.offsetBy(dx: -dx, dy: 0)
            shifted.dividers[index].container = shifted.dividers[index].container.offsetBy(dx: -dx, dy: 0)
        }
        return shifted
    }
}
