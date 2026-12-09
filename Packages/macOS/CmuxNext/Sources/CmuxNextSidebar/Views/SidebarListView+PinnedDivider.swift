import AppKit
import CmuxNextDesign

extension SidebarListViewComponents {
    /// Frame for the subtle hairline divider separating the Pinned section (`sec_pinned`)
    /// from the unpinned workspace list below it; nil when Pinned has no visible rows or
    /// nothing sits below it.
    ///
    /// During a drag right across the boundary, the divider stays below an open Pinned slot
    /// and above an open unpinned slot so the pin/unpin seam is unmistakable before release.
    func pinnedDividerFrame(in layout: SidebarLayout) -> CGRect? {
        func isPinnedSection(_ section: SectionID) -> Bool {
            switch section {
            case .pinned, .custom(SidebarDocStore.pinnedSection): true
            case .machine, .custom: false
            }
        }
        let hidden = shownDrag?.hiddenKeys ?? []
        guard let lastPinnedIndex = layout.rows.lastIndex(where: { isPinnedSection($0.section) && $0.height > 0 && !hidden.contains($0.key) }),
              let firstUnpinned = layout.rows[(lastPinnedIndex + 1)...].first(where: { !isPinnedSection($0.section) && $0.height > 0 && !hidden.contains($0.key) })
        else { return nil }

        let thickness = Metrics.dividerThickness
        var pinnedBottom = layout.rows[lastPinnedIndex].maxY
        var unpinnedTop = firstUnpinned.y

        if let gapY = layout.gapY, layout.gapHeight > 0, gapY >= pinnedBottom - 0.5, gapY < unpinnedTop {
            if case let .position(pos)? = shownDrag?.target, isPinnedSection(pos.section) {
                pinnedBottom = max(pinnedBottom, gapY + layout.gapHeight)
            } else {
                unpinnedTop = min(unpinnedTop, gapY)
            }
        } else if shownDrag?.group != nil {
            let gap = unpinnedTop - pinnedBottom
            let restGap = metrics.sectionSpacing + layout.rowSpacing
            if gap > restGap + 4 {
                if case let .position(pos)? = shownDrag?.target, isPinnedSection(pos.section) {
                    pinnedBottom = unpinnedTop - restGap
                } else {
                    unpinnedTop = pinnedBottom + restGap
                }
            }
        }

        let scale = max(1, window?.backingScaleFactor ?? 2)
        let midY = (pinnedBottom + unpinnedTop - thickness) / 2
        let snappedY = (midY * scale).rounded() / scale
        return CGRect(x: inset, y: snappedY, width: max(0, indentWidth), height: thickness)
    }
}
