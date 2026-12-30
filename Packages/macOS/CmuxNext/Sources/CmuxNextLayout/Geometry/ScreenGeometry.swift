public import CmuxNextDesign
public import CoreGraphics

/// Resize handle on a column's trailing edge (columns mode). A docked
/// column's handle is on its inner edge: the leading edge of a right-edge
/// column, which grows to the left.
public nonisolated struct ColumnEdgeGeometry: Hashable, Sendable {
    public var column: ColumnID
    public var columnFrame: CGRect
    public var hitFrame: CGRect
    /// Set for a docked column's handle (view coordinates, fixed).
    public var dockEdge: DockEdge? = nil
    /// Horizontal for a column edge; vertical for a top or bottom dock's
    /// inner edge (a horizontal line dragged up and down).
    public var axis: SplitAxis = .horizontal
}

/// A "new column" drop zone centered on a column gap.
public nonisolated struct ColumnGapZone: Hashable, Sendable {
    /// Insert after this column; nil = before the first column.
    public var after: ColumnID?
    public var frame: CGRect
}

/// All frames for one screen, in content space (top-left origin; in columns
/// mode, x runs over the full scrollable strip, starting at the strip's own
/// origin `stripMinX`). Docked columns, their panes and dividers are in view
/// coordinates and never scroll (`fixedPanes`, `fixedSplits`, `dock`).
public nonisolated struct ScreenGeometry: Hashable, Sendable {
    public var viewport: CGSize
    public var panes: [PaneID: CGRect] = [:]
    public var dividers: [DividerGeometry] = []
    public var columns: [ColumnID: CGRect] = [:]
    public var columnOrder: [ColumnID] = []
    public var columnEdges: [ColumnEdgeGeometry] = []
    public var gapZones: [ColumnGapZone] = []
    public var contentWidth: CGFloat
    public var snapOffsets: [CGFloat] = [0]
    public var isColumns: Bool
    /// The strip's origin and viewport width in view coordinates. Without a
    /// docked docked column they are 0 and the viewport width.
    public var stripMinX: CGFloat = 0
    public var stripWidth: CGFloat = 0
    /// The strip's vertical range in view coordinates: top and bottom docks
    /// move it (layout-model.md F2). Without them, 0 and the viewport height.
    public var stripMinY: CGFloat = 0
    public var stripHeight: CGFloat = 0
    /// The x range of the strip nothing covers (view coordinates).
    public var uncoveredMinX: CGFloat = 0
    public var uncoveredMaxX: CGFloat = 0
    public var uncoveredMinY: CGFloat = 0
    public var uncoveredMaxY: CGFloat = 0
    /// Where strip panes are clipped (view coordinates).
    public var clipMinX: CGFloat = 0
    public var clipMaxX: CGFloat = 0
    public var clipMinY: CGFloat = 0
    public var clipMaxY: CGFloat = 0
    /// Docked columns at their edges, and what of them never scrolls.
    public var dock: [DockColumnFrame] = []
    public var fixedPanes: Set<PaneID> = []
    /// The orientation the docks were placed with; stacking reads it (F4).
    public var frameOrientation: FrameOrientation = .columnMajor
    public var fixedSplits: Set<SplitID> = []
    /// Columns with two or more rows (plans/cmux-next/rows.md), their row
    /// frames and the handles between rows. Row content is in content space
    /// before the column's own vertical offset (`shiftingRows`).
    public var rowStacks: [ColumnID: RowStackGeometry] = [:]
    public var rowEdges: [RowEdgeGeometry] = []
    /// The row column holding each pane and split divider: what that
    /// column's vertical offset moves.
    public var rowColumnOfPane: [PaneID: ColumnID] = [:]
    public var rowColumnOfSplit: [SplitID: ColumnID] = [:]
    /// Horizontal scroll areas (plans/cmux-next/scroll-areas-DESIGN.md G5), keyed by their
    /// root split, and the area holding each pane and split divider. Empty while
    /// `LayoutStyle.scrollAreasEnabled` is off.
    public var scrollAreas: [SplitID: ScrollAreaGeometry] = [:]
    public var scrollAreaOfPane: [PaneID: SplitID] = [:]
    public var scrollAreaOfSplit: [SplitID: SplitID] = [:]
    /// The screen's floating panes, back to front (`placingFloating`): each has its pane frame in `panes` (view
    /// coordinates, never scrolled, so it is one of `fixedPanes`) and its card, which holds the pane, here.
    public var floating: [PaneID] = []
    public var floatingCards: [PaneID: CGRect] = [:]

    public static func compute(_ layout: ScreenLayout, viewport: CGSize, style: LayoutStyle, scale: CGFloat = 2) -> ScreenGeometry {
        switch layout {
        case let .splits(root):
            var geometry = ScreenGeometry(viewport: viewport, contentWidth: viewport.width, isColumns: false,
                                          stripWidth: viewport.width, stripHeight: viewport.height, uncoveredMaxX: viewport.width,
                                          uncoveredMaxY: viewport.height, clipMaxX: viewport.width, clipMaxY: viewport.height)
            geometry.layoutTreeIntoSelf(root, in: CGRect(origin: .zero, size: viewport), style: style, scale: scale)
            return geometry
        case let .columns(all):
            if style.prototype.model != .off,
               let prototype = LayoutModelPrototype.geometry(all, viewport: viewport, style: style, scale: scale) {
                return prototype
            }
            let gap = style.stripGap
            let outerGap = style.stripOuterGap
            let parts = DockStripGeometry.docks(all)
            func minimum(_ column: LayoutColumn) -> CGFloat { column.minimumSize(style: style).width }
            func minimumHeight(_ column: LayoutColumn) -> CGFloat { column.minimumSize(style: style).height }
            let placement = DockStripGeometry.place(
                left: parts.left.map { ($0, minimum($0)) }, right: parts.right.map { ($0, minimum($0)) },
                top: parts.top.map { ($0, minimumHeight($0)) }, bottom: parts.bottom.map { ($0, minimumHeight($0)) },
                viewport: viewport, gap: gap, outerGap: outerGap, orientation: style.frameOrientation, scale: scale
            )
            let columns = parts.scrolling
            let stripViewport = CGSize(width: placement.stripWidth, height: placement.stripHeight)
            var widths: [Double] = []
            var minimumWidths: [CGFloat] = []
            widths.reserveCapacity(columns.count)
            minimumWidths.reserveCapacity(columns.count)
            for column in columns {
                widths.append(column.width)
                minimumWidths.append(minimum(column))
            }
            var strip = ColumnStripGeometry.frames(widths: widths, viewport: stripViewport, gap: gap, outerGap: outerGap,
                                                   scale: scale, minimumWidths: minimumWidths)
            if placement.leadingInset > 0 || placement.trailingInset > 0 || placement.stripMinY > 0 {
                for index in strip.frames.indices {
                    strip.frames[index] = strip.frames[index].offsetBy(dx: placement.leadingInset, dy: placement.stripMinY)
                }
                strip.contentWidth += placement.leadingInset + placement.trailingInset
            }
            var geometry = ScreenGeometry(viewport: viewport, contentWidth: strip.contentWidth, isColumns: true,
                                          stripMinX: placement.stripMinX, stripWidth: placement.stripWidth,
                                          stripMinY: placement.stripMinY, stripHeight: placement.stripHeight,
                                          uncoveredMinX: placement.uncoveredMinX, uncoveredMaxX: placement.uncoveredMaxX,
                                          uncoveredMinY: placement.uncoveredMinY, uncoveredMaxY: placement.uncoveredMaxY,
                                          clipMinX: placement.clipMinX, clipMaxX: placement.clipMaxX,
                                          clipMinY: placement.clipMinY, clipMaxY: placement.clipMaxY, dock: placement.dock)
            geometry.frameOrientation = style.frameOrientation
            geometry.columns.reserveCapacity(columns.count + placement.dock.count)
            geometry.panes.reserveCapacity(all.count)
            geometry.columnOrder.reserveCapacity(columns.count)
            geometry.columnEdges.reserveCapacity(columns.count + placement.dock.count)
            geometry.gapZones.reserveCapacity(columns.count + 1)
            let stripY = placement.stripMinY, stripH = placement.stripHeight
            let edgeHit = style.columnEdgeHitThickness
            let dropWidth = max(gap, style.newColumnDropWidth)
            let firstGapMid = (strip.frames.first?.minX ?? outerGap) - outerGap / 2
            geometry.gapZones.append(ColumnGapZone(after: nil, frame: CGRect(x: firstGapMid - dropWidth / 2, y: stripY, width: dropWidth, height: stripH)))
            for (column, frame) in zip(columns, strip.frames) {
                geometry.columns[column.id] = frame
                geometry.columnOrder.append(column.id)
                geometry.layoutContentIntoSelf(of: column, in: frame, style: style, scale: scale)
                let gapMid = frame.maxX + gap / 2
                geometry.columnEdges.append(ColumnEdgeGeometry(
                    column: column.id,
                    columnFrame: frame,
                    hitFrame: DividerBand(axis: .horizontal, center: gapMid, lineThickness: style.columnEdgeLineThickness,
                                          hitThickness: edgeHit, crossStart: stripY, crossLength: stripH, scale: scale).hit
                ))
                geometry.gapZones.append(ColumnGapZone(after: column.id, frame: CGRect(x: gapMid - dropWidth / 2, y: stripY, width: dropWidth, height: stripH)))
            }
            geometry.snapOffsets = ColumnStripGeometry.snapOffsets(frames: strip.frames, contentWidth: strip.contentWidth,
                                                                   viewportWidth: placement.stripWidth, gap: gap, outerGap: outerGap)
            for entry in placement.dock {
                if let column = parts.dock(entry.dock.edge), column.id == entry.column {
                    geometry.addDock(column, frame: entry, style: style, scale: scale)
                } else if let column = all.first(where: { $0.id == entry.column }) {
                    geometry.addDock(column, frame: entry, style: style, scale: scale)
                }
            }
            return geometry
        }
    }

    public var maxOffset: CGFloat {
        ColumnStripGeometry.maxOffset(contentWidth: contentWidth, viewportWidth: stripWidth)
    }

    /// Lays out a docked column's split tree at its fixed frame, with its
    /// resize handle on the inner edge.
    private mutating func addDock(_ column: LayoutColumn, frame entry: DockColumnFrame, style: LayoutStyle, scale: CGFloat) {
        // G5: a docked column holds rows like any column.
        let dividerStart = dividers.count
        layoutContentIntoSelf(of: column, in: entry.frame, style: style, scale: scale)
        columns[column.id] = entry.frame
        if column.hasRows {
            for row in column.rows { row.root.forEachPane { fixedPanes.insert($0) } }
        } else {
            column.root.forEachPane { fixedPanes.insert($0) }
        }
        for index in dividerStart..<dividers.count { fixedSplits.insert(dividers[index].id) }
        // The handle is centered on the strip gap beside the dock's inner
        // edge (`DockStripGeometry.place` leaves one `stripGap` there), like
        // every other handle: its line draws in the middle of the space
        // between the dock's panes and the strip's (u2345). Where the strip's
        // last column sits flush with a right dock, its own edge handle lies
        // under this one and the dock takes that gap's drag (`rank`).
        let gap = style.stripGap
        let axis: SplitAxis = entry.dock.edge.isBand ? .vertical : .horizontal
        let center = switch entry.dock.edge {
        case .left: entry.frame.maxX + gap / 2
        case .right: entry.frame.minX - gap / 2
        case .top: entry.frame.maxY + gap / 2
        case .bottom: entry.frame.minY - gap / 2
        }
        let band = DividerBand(axis: axis, center: center, lineThickness: style.columnEdgeLineThickness,
                               hitThickness: style.columnEdgeHitThickness,
                               crossStart: axis == .horizontal ? entry.frame.minY : entry.frame.minX,
                               crossLength: axis == .horizontal ? entry.frame.height : entry.frame.width, scale: scale)
        columnEdges.append(ColumnEdgeGeometry(column: column.id, columnFrame: entry.frame, hitFrame: band.hit,
                                              dockEdge: entry.dock.edge, axis: axis))
    }

    /// A column's panes and dividers in `frame`: its split tree, or its rows
    /// stacked top to bottom with each row's tree inside (rows.md G1, G2).
    /// Rows turned off (`style.rowsEnabled`) fit the column and never
    /// scroll (O3).
    mutating func layoutContent(of column: LayoutColumn, in frame: CGRect, style: LayoutStyle, scale: CGFloat) -> SplitLayoutResult {
        guard column.hasRows else { return layoutTree(column.root, in: frame, style: style, scale: scale) }
        let rowGap = style.shellIslands ? 0 : style.stripGap
        let stack = RowStackGeometry.compute(column: column.id, rows: column.rows,
                                             minimumHeights: column.rows.map { SplitGeometry.minimumSize(of: $0.root, style: style).height },
                                             in: frame, gap: rowGap, fits: !style.rowsEnabled, scale: scale)
        rowStacks[column.id] = stack
        rowEdges.append(contentsOf: stack.edges(lineThickness: style.dividerThickness, hitThickness: style.columnEdgeHitThickness, scale: scale))
        var result = SplitLayoutResult()
        for (row, placed) in zip(column.rows, stack.rows) {
            let inner = layoutTree(row.root, in: placed.frame, style: style, scale: scale)
            result.panes.merge(inner.panes) { _, new in new }
            result.dividers.append(contentsOf: inner.dividers)
        }
        for pane in result.panes.keys { rowColumnOfPane[pane] = column.id }
        for divider in result.dividers { rowColumnOfSplit[divider.id] = column.id }
        return result
    }

    mutating func layoutContentIntoSelf(of column: LayoutColumn, in frame: CGRect, style: LayoutStyle, scale: CGFloat) {
        guard column.hasRows else {
            layoutTreeIntoSelf(column.root, in: frame, style: style, scale: scale)
            return
        }
        let rowGap = style.shellIslands ? 0 : style.stripGap
        let stack = RowStackGeometry.compute(column: column.id, rows: column.rows,
                                             minimumHeights: column.rows.map { SplitGeometry.minimumSize(of: $0.root, style: style).height },
                                             in: frame, gap: rowGap, fits: !style.rowsEnabled, scale: scale)
        rowStacks[column.id] = stack
        rowEdges.append(contentsOf: stack.edges(lineThickness: style.dividerThickness, hitThickness: style.columnEdgeHitThickness, scale: scale))
        let dividerStart = dividers.count
        for (row, placed) in zip(column.rows, stack.rows) {
            layoutTreeIntoSelf(row.root, in: placed.frame, style: style, scale: scale)
            row.root.forEachPane { rowColumnOfPane[$0] = column.id }
        }
        for index in dividerStart..<dividers.count { rowColumnOfSplit[dividers[index].id] = column.id }
    }

    /// This geometry with each row column's content moved up by its
    /// vertical offset (`offsets`, content points): what the view shows and
    /// hit-tests at those offsets. Column frames and row stacks stay.
    public func shiftingRows(_ offsets: [ColumnID: CGFloat]) -> ScreenGeometry {
        guard !rowStacks.isEmpty, !offsets.isEmpty else { return self }
        var hasLive = false
        for (key, value) in offsets where value != 0 && rowStacks[key] != nil {
            hasLive = true
            break
        }
        guard hasLive else { return self }
        var shifted = self
        for (pane, column) in rowColumnOfPane {
            guard let dy = offsets[column], dy != 0, rowStacks[column] != nil, let rect = panes[pane] else { continue }
            shifted.panes[pane] = rect.offsetBy(dx: 0, dy: -dy)
        }
        for index in shifted.dividers.indices {
            let id = shifted.dividers[index].id
            guard let column = rowColumnOfSplit[id], let dy = offsets[column], dy != 0, rowStacks[column] != nil else { continue }
            shifted.dividers[index].frame = shifted.dividers[index].frame.offsetBy(dx: 0, dy: -dy)
            shifted.dividers[index].hitFrame = shifted.dividers[index].hitFrame.offsetBy(dx: 0, dy: -dy)
            shifted.dividers[index].container = shifted.dividers[index].container.offsetBy(dx: 0, dy: -dy)
        }
        for index in shifted.rowEdges.indices {
            let column = shifted.rowEdges[index].column
            guard let dy = offsets[column], dy != 0, rowStacks[column] != nil else { continue }
            shifted.rowEdges[index].hitFrame = shifted.rowEdges[index].hitFrame.offsetBy(dx: 0, dy: -dy)
        }
        return shifted
    }

    /// True for a pane, divider or column edge that the scroll moves.
    public func scrolls(pane: PaneID) -> Bool { !fixedPanes.contains(pane) }

    /// This geometry with `list` (back to front) above the tiled panes: each floating pane's card at its fractions
    /// of the viewport and its pane inside the card. The tiled frames stay as they are.
    public func placingFloating(_ list: [LayoutFloatingPane], scale: CGFloat) -> ScreenGeometry {
        guard !list.isEmpty else { return self }
        var placed = self
        for entry in list where placed.floatingCards[entry.pane] == nil {
            let card = entry.rect(in: viewport, scale: scale)
            placed.floatingCards[entry.pane] = card
            placed.floating.append(entry.pane)
            placed.panes[entry.pane] = LayoutFloatingPane.paneRect(inCard: card)
            placed.fixedPanes.insert(entry.pane)
        }
        return placed
    }

    /// The view x of strip content x at scroll `offset`.
    public func viewShift(offset: CGFloat) -> CGFloat { stripMinX - offset }

    /// The docked column holding `pane`, if any.
    public func dockFrame(containing pane: PaneID) -> DockColumnFrame? {
        // A pane in a scroll area may sit past the dock's edge: its area's window does not.
        guard fixedPanes.contains(pane), floatingCards[pane] == nil, let rect = scrollAreaWindow(of: pane) ?? panes[pane] else { return nil }
        return dock.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }
    }

    /// Column frames in column order.
    public var orderedColumnFrames: [CGRect] { columnOrder.compactMap { columns[$0] } }
}
