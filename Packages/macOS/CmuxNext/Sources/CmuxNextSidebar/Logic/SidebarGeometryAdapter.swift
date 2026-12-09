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
    private var sourceMetrics: SidebarLayoutMetrics?
    private var expanded = false
    private var rowCount = 0

    /// Captures the parametric geometry of `layout` laid out under `metrics` & `options`.
    func sync(layout: SidebarLayout, metrics base: SidebarLayoutMetrics, options: SidebarLayoutOptions) {
        let m = base.resolved(for: options)
        let gm = Self.geometryMetrics(from: m)
        sourceMetrics = base
        activeMetrics = gm
        expanded = options.expanded && !options.workspacesAsTabs
        rowCount = layout.rows.count
        isProjected = false
        guard layout.gapY == nil, layout.pinnedChatsY == nil, layout.earlierChatsY == nil, !layout.rows.isEmpty else {
            tree = SidebarGeometryTree()
            return
        }
        tree = SidebarGeometryTree(Self.leaves(from: layout, metrics: m), leadingTopPadding: layout.leadingTopPadding)
    }

    /// Updates adapter state after `SidebarListView.apply` without rebuilding the full B-tree:
    /// O(1) while the tree is lazy (no density switch yet), or incremental O(log W) on 1-row splices/resizes when warm.
    func noteApplied(
        layout: SidebarLayout, old: SidebarLayout, metrics base: SidebarLayoutMetrics,
        options: SidebarLayoutOptions, splice: SidebarListSplice?, resized: [SidebarRowKey] = []
    ) {
        let m = base.resolved(for: options)
        let gm = Self.geometryMetrics(from: m)
        let nextExpanded = options.expanded && !options.workspacesAsTabs
        let valid = layout.gapY == nil && layout.pinnedChatsY == nil && layout.earlierChatsY == nil && !layout.rows.isEmpty
        let hadWarmTree = !tree.isEmpty && nextExpanded == expanded && sourceMetrics == base && valid && tree.leadingTopPadding == layout.leadingTopPadding
        sourceMetrics = base
        activeMetrics = gm
        expanded = nextExpanded
        rowCount = layout.rows.count
        isProjected = false
        guard hadWarmTree, let splice else {
            if !tree.isEmpty { tree = SidebarGeometryTree() }
            return
        }
        if !resized.isEmpty, splice.inserted.isEmpty, splice.removed.isEmpty, splice.moved.isEmpty, tree.count == layout.rows.count {
            for key in resized {
                guard let pos = layout.position(of: key) else { tree = SidebarGeometryTree(); return }
                tree.replace(at: pos, with: Self.makeLeaf(layout: layout, at: pos, metrics: m, gm: gm))
            }
            return
        }
        if splice.inserted.count == 1, splice.removed.isEmpty, splice.moved.isEmpty,
           tree.count + 1 == layout.rows.count, let pos = layout.position(of: splice.inserted[0]) {
            tree.insert(Self.makeLeaf(layout: layout, at: pos, metrics: m, gm: gm), at: pos)
            if pos > 0 { tree.replace(at: pos - 1, with: Self.makeLeaf(layout: layout, at: pos - 1, metrics: m, gm: gm)) }
            return
        }
        if splice.removed.count == 1, splice.inserted.isEmpty, splice.moved.isEmpty,
           tree.count == layout.rows.count + 1, let oldPos = old.position(of: splice.removed[0]), oldPos < tree.count {
            _ = tree.remove(at: oldPos)
            if oldPos > 0, oldPos - 1 < layout.rows.count {
                tree.replace(at: oldPos - 1, with: Self.makeLeaf(layout: layout, at: oldPos - 1, metrics: m, gm: gm))
            }
            return
        }
        tree = SidebarGeometryTree()
    }

    /// Updates adapter state after an in-place group fold (`SidebarListView.foldGroup`).
    func noteFolded(layout: SidebarLayout, metrics base: SidebarLayoutMetrics, options: SidebarLayoutOptions) {
        sourceMetrics = base
        activeMetrics = Self.geometryMetrics(from: base.resolved(for: options))
        expanded = options.expanded && !options.workspacesAsTabs
        rowCount = layout.rows.count
        isProjected = false
        if !tree.isEmpty { tree = SidebarGeometryTree() }
    }

    /// Re-evaluates document height in O(1) and returns whether this adapter can serve O(log W)
    /// frames for `nextBase` without rebuilding `SidebarLayout` or row caches.
    func canReproject(for layout: SidebarLayout, options: SidebarLayoutOptions) -> Bool {
        guard layout.gapY == nil, layout.pinnedChatsY == nil, layout.earlierChatsY == nil, !layout.rows.isEmpty else { return false }
        let wantExpanded = options.expanded && !options.workspacesAsTabs
        if !tree.isEmpty { return tree.count == layout.rows.count && wantExpanded == expanded }
        return sourceMetrics != nil && wantExpanded == expanded
    }

    /// Applies new density/scale metrics in O(1) (building the B-tree lazily once if not yet warm).
    /// Invalidates `layout.token` so `SidebarLayoutHandle` never runs against stale pre-density Rust rows;
    /// any subsequent splice materializes the projected frames before seeding the handle.
    func applyMetrics(_ nextBase: SidebarLayoutMetrics, options: SidebarLayoutOptions, to layout: inout SidebarLayout) -> Bool {
        guard canReproject(for: layout, options: options) else { return false }
        if tree.isEmpty, let base = sourceMetrics {
            sync(layout: layout, metrics: base, options: options)
            guard !tree.isEmpty, tree.count == layout.rows.count else { return false }
        }
        for (id, height) in options.blockHeights where height > 0 {
            guard let pos = layout.position(of: .block(id)), var leaf = tree.leaf(at: pos) else { continue }
            if leaf.kind != .fixed(height) || leaf.fixedDelta != 0 {
                leaf.kind = .fixed(height)
                leaf.fixedDelta = 0
                tree.replace(at: pos, with: leaf)
            }
        }
        let m = nextBase.resolved(for: options)
        let gm = Self.geometryMetrics(from: m)
        sourceMetrics = nextBase
        activeMetrics = gm
        isProjected = true
        layout.totalHeight = tree.totalHeight(with: gm)
        layout.rowSpacing = m.rowSpacing
        layout.projectedGeometry = (tree, gm)
        layout.token = 0
        return true
    }

    private static func canUpdateBlocks(from old: [String: CGFloat]?, to new: [String: CGFloat]) -> Bool {
        if old == new { return true }
        guard let old else { return false }
        let oldPositive = Set(old.compactMap { $0.value > 0 ? $0.key : nil })
        let newPositive = Set(new.compactMap { $0.value > 0 ? $0.key : nil })
        return oldPositive == newPositive
    }

    /// Instant O(1) + O(log W + visible) density/scale reprojection on `list`:
    /// avoids `rebuildRowCaches()` and `SidebarLayout.make(...)` across 1,000+ rows.
    func reprojectVisible(in list: SidebarListView) -> Bool {
        guard list.shownDrag == nil, list.external == nil, list.settling == nil, list.landing == nil,
              list.lineBlocks == nil, !list.holdsModelChange, list.leaving.isEmpty else { return false }
        let opts = list.options(includeGap: false)
        guard Self.canUpdateBlocks(from: list.drawnBlockHeights, to: opts.blockHeights) else { return false }
        guard applyMetrics(list.metrics, options: opts, to: &list.displayed) else { return false }
        list.drawnBlockHeights = opts.blockHeights
        list.spliceBase = nil
        list.poolRowHeight = nil
        list.spacePages.showsFullLayout(metrics: nil, structure: list.model.structureRevision)
        list.updateDocumentHeight()
        list.decorations.frame = list.bounds
        list.withRowGeometry {
            for (key, view) in list.rowViews {
                guard let idx = list.displayed.position(of: key) else { continue }
                let row = resolvedRow(at: idx, in: list.displayed)
                let target = list.frame(for: row)
                view.targetSize = target.size
                list.configure(view, row: row, animated: false)
                RowMotion.place(view, at: target, opening: nil, hidden: list.suppressed.contains(row.key), in: list)
                view.needsLayout = true
            }
            _ = list.groupLineViews.update(list.groupLines(list.displayed), from: [], in: list, above: list.decorations, animated: false)
        }
        list.realizeVisibleRows()
        list.inlineRename.follow()
        list.groupEditor.follow(list.groups)
        return true
    }

    /// Visible row index range overlapping `[minY, maxY]` in O(log W).
    func visibleRange(minY: CGFloat, maxY: CGFloat, fallback: SidebarLayout) -> Range<Int> {
        guard isProjected, fallback.projectedGeometry != nil, tree.count == fallback.rows.count else {
            return fallback.rowIndices(from: minY, to: maxY)
        }
        return tree.visibleRange(minY: minY, maxY: maxY, metrics: activeMetrics)
    }

    /// Exact `(y, height)` for row `index` in O(log W) without mutating `layout.rows`.
    func resolvedRow(at index: Int, in layout: SidebarLayout) -> SidebarRow {
        layout.resolvedRow(at: index)
    }

    /// Exact O(log W) hit-test under active projected metrics.
    func row(atY y: CGFloat, in layout: SidebarLayout) -> SidebarRow? {
        guard isProjected, layout.projectedGeometry != nil, tree.count == layout.rows.count else { return layout.row(at: y) }
        guard let idx = tree.index(atY: y, metrics: activeMetrics) else { return nil }
        return layout.resolvedRow(at: idx)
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

    nonisolated static func leaves(from layout: SidebarLayout, metrics m: SidebarLayoutMetrics) -> [SidebarGeometryLeaf<SidebarRowKey>] {
        let gm = geometryMetrics(from: m)
        var out: [SidebarGeometryLeaf<SidebarRowKey>] = []
        out.reserveCapacity(layout.rows.count)
        for i in layout.rows.indices {
            out.append(makeLeaf(layout: layout, at: i, metrics: m, gm: gm))
        }
        return out
    }

    nonisolated static func makeLeaf(
        layout: SidebarLayout, at i: Int, metrics m: SidebarLayoutMetrics, gm: SidebarGeometryMetrics
    ) -> SidebarGeometryLeaf<SidebarRowKey> {
        let rows = layout.rows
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
        let parametricH = leaf.rowHeight(with: gm)
        if row.height != parametricH { leaf.fixedDelta = row.height - parametricH }
        if layout.rowGaps.count == rows.count {
            let flags = layout.rowGaps[i]
            leaf.rowGapAfter = (flags & 1) != 0
            leaf.sectionGapAfter = (flags & 2) != 0
        } else if i + 1 < rows.count {
            let rawGap = rows[i + 1].y - row.maxY
            if m.rowSpacing > 0, abs(rawGap - m.rowSpacing) <= 0.001 {
                leaf.rowGapAfter = true
            } else if abs(rawGap) <= 0.001 {
                leaf.rowGapAfter = false
            } else if m.sectionSpacing > 0, abs(rawGap - m.sectionSpacing) <= 0.001 {
                leaf.sectionGapAfter = true
            } else if (m.rowSpacing > 0 || m.sectionSpacing > 0), abs(rawGap - (m.rowSpacing + m.sectionSpacing)) <= 0.001 {
                leaf.rowGapAfter = true
                leaf.sectionGapAfter = true
            } else {
                leaf.extraGapAfter = rawGap
            }
        } else {
            let trailingGap = layout.totalHeight - m.bottomPadding - row.maxY
            if m.rowSpacing > 0, abs(trailingGap - m.rowSpacing) <= 0.001 {
                leaf.rowGapAfter = true
            } else if abs(trailingGap) <= 0.001 {
                if case .block = row.key { leaf.rowGapAfter = false } else { leaf.rowGapAfter = true }
            } else if m.sectionSpacing > 0, abs(trailingGap - m.sectionSpacing) <= 0.001 {
                leaf.sectionGapAfter = true
            } else if (m.rowSpacing > 0 || m.sectionSpacing > 0), abs(trailingGap - (m.rowSpacing + m.sectionSpacing)) <= 0.001 {
                leaf.rowGapAfter = true
                leaf.sectionGapAfter = true
            } else {
                leaf.extraGapAfter = trailingGap
            }
        }
        return leaf
    }
}
