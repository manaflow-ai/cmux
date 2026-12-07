import AppKit
import CmuxNextDesign
import CmuxVisibleRows
import CoreGraphics
import Foundation

/// Parametric order-64 B-tree geometry companion for ``SidebarListView``.
///
/// Builds a ``SidebarGeometryTree`` from the current ``SidebarLayout`` once per structural change
/// so pure density/scale changes re-evaluate `totalHeight` in **O(1)** and re-frame only the
/// ~50 realized visible rows in **O(log W + visible)** — eliminating O(W) `SidebarLayout.make`
/// and `rebuildRowCaches()` beachballs when changing sidebar density at 1,000+ workspaces.
@MainActor
final class SidebarGeometryAdapter {
    private(set) var tree = SidebarGeometryTree<SidebarRowKey>()
    private(set) var activeMetrics = SidebarGeometryMetrics()
    private(set) var isProjected = false
    private var expanded = false
    private var rowCount = 0
    private var lastRealizedWorkspaces: Set<WorkspaceID> = []

    /// Captures the parametric geometry of `layout` laid out under `metrics` & `options`.
    func sync(layout: SidebarLayout, metrics base: SidebarLayoutMetrics, options: SidebarLayoutOptions) {
        let m = base.resolved(for: options)
        let gm = Self.geometryMetrics(from: m)
        activeMetrics = gm
        expanded = options.expanded && !options.workspacesAsTabs
        rowCount = layout.rows.count
        isProjected = false
        guard layout.gapY == nil, layout.pinnedChatsY == nil, layout.earlierChatsY == nil, !layout.rows.isEmpty else {
            tree = SidebarGeometryTree()
            return
        }
        tree = SidebarGeometryTree(Self.leaves(from: layout.rows, metrics: m))
    }

    /// Re-evaluates document height in O(1) and returns whether this adapter can serve O(log W)
    /// frames for `nextBase` without rebuilding `SidebarLayout` or row caches.
    func canReproject(for layout: SidebarLayout, options: SidebarLayoutOptions) -> Bool {
        guard !tree.isEmpty, tree.count == layout.rows.count, layout.gapY == nil,
              layout.pinnedChatsY == nil, layout.earlierChatsY == nil else { return false }
        return (options.expanded && !options.workspacesAsTabs) == expanded
    }

    /// Applies new density/scale metrics in O(1) without rebuilding the tree.
    func applyMetrics(_ nextBase: SidebarLayoutMetrics, options: SidebarLayoutOptions, to layout: inout SidebarLayout) -> Bool {
        guard canReproject(for: layout, options: options) else { return false }
        let m = nextBase.resolved(for: options)
        let gm = Self.geometryMetrics(from: m)
        activeMetrics = gm
        isProjected = true
        layout.totalHeight = tree.totalHeight(with: gm)
        layout.rowSpacing = m.rowSpacing
        layout.projectedGeometry = (tree, gm)
        return true
    }

    /// Instant O(1) + O(log W + visible) density/scale reprojection on `list`:
    /// avoids `rebuildRowCaches()` and `SidebarLayout.make(...)` across 1,000+ rows.
    func reprojectVisible(in list: SidebarListView) -> Bool {
        guard list.shownDrag == nil, list.external == nil, list.settling == nil, list.landing == nil else { return false }
        let opts = list.options(includeGap: false)
        guard opts.blockHeights == list.drawnBlockHeights else { return false }
        guard applyMetrics(list.metrics, options: opts, to: &list.displayed) else { return false }
        list.spliceBase = nil
        list.poolRowHeight = nil
        list.spacePages.showsFullLayout(metrics: nil, structure: list.model.structureRevision)
        list.updateDocumentHeight()
        list.decorations.frame = list.bounds
        list.withRowGeometry {
            for (key, view) in list.rowViews {
                guard let idx = list.displayed.position(of: key) else { continue }
                let row = resolvedRow(at: idx, in: &list.displayed)
                let target = list.frame(for: row)
                view.targetSize = target.size
                list.configure(view, row: row, animated: false)
                RowMotion.place(view, at: target, opening: nil, hidden: list.suppressed.contains(row.key), in: list)
            }
        }
        list.realizeVisibleRows()
        _ = list.groupLineViews.update(list.groupLines(list.displayed), from: [], in: list, above: list.decorations, animated: false)
        return true
    }

    /// Publishes the realized workspace IDs (+ selected/stuck) to `SidebarModel.onRealizedWorkspacesChanged`
    /// so `SidebarRowFeed` keeps observations armed only for visible rows.
    func notifyRealizedWorkspaces(in list: SidebarListView) {
        guard let handler = list.model.onRealizedWorkspacesChanged else { return }
        var active = Set<WorkspaceID>()
        active.reserveCapacity(list.rowViews.count + 4)
        for key in list.rowViews.keys {
            if case let .workspace(id) = key { active.insert(id) }
        }
        if case let .workspace(id)? = list.selectedRowKey { active.insert(id) }
        if case let .workspace(id)? = list.stuckHeader?.key { active.insert(id) }
        guard active != lastRealizedWorkspaces else { return }
        lastRealizedWorkspaces = active
        handler(active)
    }

    /// Visible row index range overlapping `[minY, maxY]` in O(log W).
    func visibleRange(minY: CGFloat, maxY: CGFloat, fallback: SidebarLayout) -> Range<Int> {
        guard isProjected, tree.count == fallback.rows.count else {
            return fallback.rowIndices(from: minY, to: maxY)
        }
        return tree.visibleRange(minY: minY, maxY: maxY, metrics: activeMetrics)
    }

    /// Exact `(y, height)` for row `index` in O(log W), stamping `layout.rows[index]` if projected.
    func resolvedRow(at index: Int, in layout: inout SidebarLayout) -> SidebarRow {
        guard isProjected, index >= 0, index < layout.rows.count,
              let f = tree.frame(at: index, metrics: activeMetrics) else {
            return layout.rows[index]
        }
        if layout.rows[index].y != f.y || layout.rows[index].height != f.height {
            layout.updateRows(index..<(index + 1)) { row in
                row.y = f.y
                row.height = f.height
            }
        }
        return layout.rows[index]
    }

    /// Exact O(log W) hit-test under active projected metrics.
    func row(atY y: CGFloat, in layout: inout SidebarLayout) -> SidebarRow? {
        guard isProjected, tree.count == layout.rows.count else { return layout.row(at: y) }
        guard let idx = tree.index(atY: y, metrics: activeMetrics) else { return nil }
        return resolvedRow(at: idx, in: &layout)
    }

    // MARK: Parametric Mapping

    nonisolated static func geometryMetrics(from m: SidebarLayoutMetrics) -> SidebarGeometryMetrics {
        let step = m.rowStep
        let lineDelta = m.rowHeightWithSubtitle - m.rowHeight
        return SidebarGeometryMetrics(
            oneLineHeight: step,
            twoLineHeight: max(step, m.rowHeight + lineDelta),
            threeLineHeight: max(step, m.rowHeight + 2 * lineDelta),
            sectionHeaderHeight: m.sectionHeaderHeight,
            emptyRowHeight: m.emptySectionHeight,
            statusLineHeight: m.statusLineHeight,
            statusBlockHeight: m.statusBottomPadding,
            progressBarHeight: m.progressBarHeight,
            rowSpacing: m.rowSpacing,
            sectionSpacing: m.sectionSpacing,
            topPadding: m.topPadding,
            bottomPadding: m.bottomPadding
        )
    }

    nonisolated static func leaves(from rows: [SidebarRow], metrics m: SidebarLayoutMetrics) -> [SidebarGeometryLeaf<SidebarRowKey>] {
        let gm = geometryMetrics(from: m)
        var out: [SidebarGeometryLeaf<SidebarRowKey>] = []
        out.reserveCapacity(rows.count)
        for i in rows.indices {
            let row = rows[i]
            let kind: SidebarGeometryLeaf<SidebarRowKey>.Kind
            var statusLines: UInt16 = 0
            var statusBlocks: UInt16 = 0
            var hasProgress = false
            switch row.key {
            case .section:
                kind = .sectionHeader
            case .emptySection, .emptyGroup:
                kind = .emptyRow
            case .block:
                kind = .fixed(row.height)
            case .workspace:
                if let content = row.content {
                    let extraLines = (content.detail == nil ? 0 : 1) + (content.meta == nil ? 0 : 1)
                    kind = extraLines == 0 ? .oneLine : extraLines == 1 ? .twoLine : .threeLine
                    statusLines = UInt16(content.status?.lines.count ?? 0)
                    statusBlocks = content.status != nil ? 1 : 0
                    hasProgress = content.status != nil && content.progress != nil
                } else {
                    kind = .oneLine
                }
            default:
                kind = .oneLine
            }
            var leaf = SidebarGeometryLeaf(
                id: row.key, kind: kind, statusLines: statusLines, statusBlocks: statusBlocks,
                hasProgressBar: hasProgress, isNavigable: { if case .workspace = row.key { true } else { false } }(),
                isStickyHeader: { if case .section = row.key { true } else if case .group = row.key { true } else { false } }()
            )
            // Capture any custom row height delta not represented by the standard parametric terms.
            let parametricH = leaf.rowHeight(with: gm)
            if abs(row.height - parametricH) > 0.001 { leaf.fixedDelta = row.height - parametricH }
            // Classify trailing gap to next row cleanly so density spacing scales proportionally.
            if i + 1 < rows.count {
                let rawGap = rows[i + 1].y - row.maxY
                if abs(rawGap - m.rowSpacing) <= 0.001 {
                    leaf.rowGapAfter = true
                } else if abs(rawGap - m.sectionSpacing) <= 0.001 {
                    leaf.sectionGapAfter = true
                } else if abs(rawGap - (m.rowSpacing + m.sectionSpacing)) <= 0.001 {
                    leaf.rowGapAfter = true
                    leaf.sectionGapAfter = true
                } else {
                    leaf.extraGapAfter = rawGap
                }
            }
            out.append(leaf)
        }
        return out
    }
}
