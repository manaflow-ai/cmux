public import CoreGraphics
import CmuxNextDesign

/// Every size the vertical tab list uses. Plain data so the layout is testable with fixed numbers;
/// `current` reads the density tokens and the Debug Settings tunables.
public struct VerticalTabListMetrics: Equatable, Sendable {
    public var rowHeight: CGFloat
    public var rowSpacing: CGFloat
    /// Horizontal inset of the rows from the list's edges.
    public var padding: CGFloat
    /// Space above the first row and below the last.
    public var verticalPadding: CGFloat
    public var iconSize: CGFloat
    /// A group's header row (its color pill and name).
    public var headerHeight: CGFloat
    /// A group's header collapsed to icons: a short bar of its color.
    public var iconsOnlyHeaderHeight: CGFloat
    /// The gap with its hairline between the pinned tiles and the other tabs.
    public var separatorHeight: CGFloat
    /// How far a group's tabs sit in from the other tabs, room for the group's line.
    public var groupIndent: CGFloat
    public var groupLineWidth: CGFloat
    /// Side of a pinned tab's square tile.
    public var tileSize: CGFloat
    public var tileSpacing: CGFloat
    public var cornerRadius: CGFloat

    public init(rowHeight: CGFloat = 28, rowSpacing: CGFloat = 1, padding: CGFloat = 6, verticalPadding: CGFloat = 6, iconSize: CGFloat = 16,
                headerHeight: CGFloat = 24, iconsOnlyHeaderHeight: CGFloat = 8, separatorHeight: CGFloat = 9, groupIndent: CGFloat = 8,
                groupLineWidth: CGFloat = 2, tileSize: CGFloat = 32, tileSpacing: CGFloat = 4, cornerRadius: CGFloat? = nil) {
        self.rowHeight = rowHeight
        self.rowSpacing = rowSpacing
        self.padding = padding
        self.verticalPadding = verticalPadding
        self.iconSize = iconSize
        self.headerHeight = headerHeight
        self.iconsOnlyHeaderHeight = iconsOnlyHeaderHeight
        self.separatorHeight = separatorHeight
        self.groupIndent = groupIndent
        self.groupLineWidth = groupLineWidth
        self.tileSize = tileSize
        self.tileSpacing = tileSpacing
        self.cornerRadius = cornerRadius ?? Metrics.tabCornerRadius // nil: a tab bar tab's corner
    }

    /// The live tokens: rows as tall as the strip's tabs, tiles as wide as the collapsed list allows. A density's
    /// `verticalTab*` tokens (the Density Playground's Pane tab list) set each size exactly.
    public static var current: VerticalTabListMetrics {
        let token = Metrics.densityToken
        let rowHeight = token("verticalTabRowHeight") ?? Metrics.tabHeight
        let padding = token("verticalTabPadding") ?? Metrics.space2
        let iconSize = token("verticalTabIconSize") ?? Metrics.iconSize
        let tile = token("verticalTabTileSize")
            ?? max(iconSize + Metrics.space2, min(rowHeight + Metrics.space1, VerticalTabTunables.collapsedWidth.value - 2 * padding))
        return VerticalTabListMetrics(
            rowHeight: rowHeight, rowSpacing: VerticalTabTunables.rowSpacing.value, padding: padding, verticalPadding: Metrics.space2,
            iconSize: iconSize, headerHeight: token("verticalTabHeaderHeight") ?? max(Metrics.space6, rowHeight - Metrics.space1),
            iconsOnlyHeaderHeight: Metrics.space3, separatorHeight: Metrics.space3, groupIndent: token("verticalTabIndent") ?? Metrics.space3,
            groupLineWidth: VerticalTabTunables.groupLineWidth.value, tileSize: tile, tileSpacing: Metrics.space1,
            cornerRadius: token("verticalTabCornerRadius") ?? Metrics.tabCornerRadius
        )
    }
}

/// Where every row of the vertical tab list goes (Edge's and Chrome's vertical tabs): pinned tabs as a
/// wrapping grid of icon tiles, a separator, then one row per tab in `TabStripModel.orderedTabs` order,
/// each group's tabs under a header of its color (hidden while it is collapsed), then New Tab.
/// Content coordinates: y grows down from the top of the list, before scrolling.
public struct VerticalTabListLayout: Equatable {
    public enum RowKind: Hashable, Sendable {
        case pinned(TabID)
        case tab(TabID)
        case groupHeader(TabGroupID)
        case separator
        case newTab
    }

    public struct Row: Equatable {
        public var kind: RowKind
        public var frame: CGRect
        /// The group a tab row belongs to, or a header's group.
        public var group: TabGroupID?
        /// A tab's index in `tabs` (display order, pinned first).
        public var index: Int?
    }

    /// The solid line in a group's color along the leading edge of its shown tabs, joined across them
    /// (Chrome's group line).
    public struct GroupLine: Equatable {
        public var group: TabGroupID
        public var frame: CGRect
    }

    /// Where a dragged tab would land: before `tabs[index]` (`tabs.count`: at the end), inside `group`
    /// or outside every group, and the insertion mark to draw.
    public struct Slot: Equatable {
        public var index: Int
        public var group: TabGroupID?
        public var indicator: CGRect
    }

    public let tabs: [TabItem]
    public let groups: [TabGroupItem]
    public let width: CGFloat
    /// Collapsed to icons: no titles, one column of pinned tiles, group headers as bars.
    public let iconsOnly: Bool
    public let metrics: VerticalTabListMetrics
    public private(set) var rows: [Row] = []
    public private(set) var groupLines: [GroupLine] = []
    /// Each group's whole extent, its header through its last shown member (the header alone when collapsed). A
    /// group with no color draws its pane here instead of a line, so it still reads as one group.
    public private(set) var groupPanes: [GroupLine] = []
    public private(set) var contentHeight: CGFloat = 0
    /// Columns of the pinned grid.
    public private(set) var pinnedColumns = 1
    /// Index in `rows` where vertically monotonic non-pinned rows begin.
    private var unpinnedStart = 0
    /// Number of pinned tile rows at the start of `rows`.
    private var pinnedCount = 0

    /// - Parameter tabs: `TabStripModel.orderedTabs` (pinned first, each group's members together).
    public init(tabs: [TabItem], groups: [TabGroupItem], showsNewTab: Bool, iconsOnly: Bool, width: CGFloat, metrics: VerticalTabListMetrics) {
        self.tabs = tabs
        self.groups = groups
        self.width = width
        self.iconsOnly = iconsOnly
        self.metrics = metrics
        rows.reserveCapacity(tabs.count + groups.count + 2)
        var y = metrics.verticalPadding
        let hasUnpinned = tabs.contains { !$0.isPinned }
        y = placePinned(from: y, hasMore: showsNewTab || hasUnpinned)
        unpinnedStart = rows.count
        y = placeUnpinned(from: y)
        if showsNewTab {
            rows.append(Row(kind: .newTab, frame: CGRect(x: metrics.padding, y: y, width: rowWidth, height: metrics.rowHeight)))
            y += metrics.rowHeight + metrics.rowSpacing
        }
        let placedAny = rows.count > pinnedCount
        contentHeight = (placedAny ? y - metrics.rowSpacing : y) + metrics.verticalPadding
    }

    private var rowWidth: CGFloat { max(0, width - 2 * metrics.padding) }

    private func group(_ id: TabGroupID?) -> TabGroupItem? {
        id.flatMap { id in groups.first { $0.id == id } }
    }

    private mutating func placePinned(from top: CGFloat, hasMore: Bool) -> CGFloat {
        var count = 0
        for tab in tabs where tab.isPinned { count += 1 }
        pinnedCount = count
        guard count > 0 else { return top }
        let m = metrics
        let columns = iconsOnly ? 1 : max(1, Int((rowWidth + m.tileSpacing) / (m.tileSize + m.tileSpacing)))
        pinnedColumns = columns
        let centeredX = ((width - m.tileSize) / 2).rounded()
        let stride = m.tileSize + m.tileSpacing
        var n = 0
        for index in tabs.indices where tabs[index].isPinned {
            let column = n % columns, line = n / columns
            let x = iconsOnly ? centeredX : m.padding + CGFloat(column) * stride
            let frame = CGRect(x: x, y: top + CGFloat(line) * stride, width: m.tileSize, height: m.tileSize)
            rows.append(Row(kind: .pinned(tabs[index].id), frame: frame, index: index))
            n += 1
        }
        let lines = (count + columns - 1) / columns
        var y = top + CGFloat(lines) * m.tileSize + CGFloat(lines - 1) * m.tileSpacing
        guard hasMore else { return y }
        rows.append(Row(kind: .separator, frame: CGRect(x: m.padding, y: y, width: rowWidth, height: m.separatorHeight)))
        y += m.separatorHeight
        return y
    }

    private mutating func placeUnpinned(from top: CGFloat) -> CGFloat {
        let m = metrics, iconsOnly = iconsOnly, rowWidth = rowWidth
        var groupByID: [TabGroupID: TabGroupItem] = [:]
        if !groups.isEmpty {
            groupByID.reserveCapacity(groups.count)
            for item in groups where groupByID[item.id] == nil {
                groupByID[item.id] = item
            }
        }
        var y = top
        var current: TabGroupID?
        var lineStart: (group: TabGroupID, y: CGFloat)?
        var lines: [GroupLine] = []
        var panes: [GroupLine] = []
        var paneStart: (group: TabGroupID, y: CGFloat)?
        var lastBottom = y
        func endLine() {
            defer { lineStart = nil; paneStart = nil }
            if let start = paneStart {
                panes.append(GroupLine(group: start.group, frame: CGRect(x: m.padding, y: start.y, width: rowWidth, height: lastBottom - start.y)))
            }
            guard let start = lineStart, lastBottom > start.y else { return }
            let x = iconsOnly ? 1 : m.padding + (m.groupIndent - m.groupLineWidth) / 2
            lines.append(GroupLine(group: start.group, frame: CGRect(x: x, y: start.y, width: m.groupLineWidth, height: lastBottom - start.y)))
        }
        for index in tabs.indices where !tabs[index].isPinned {
            let tab = tabs[index]
            let owner = tab.groupID.flatMap { groupByID[$0] }
            if owner?.id != current {
                endLine()
                current = owner?.id
                if let owner {
                    let height = iconsOnly ? m.iconsOnlyHeaderHeight : m.headerHeight
                    rows.append(Row(kind: .groupHeader(owner.id), frame: CGRect(x: m.padding, y: y, width: rowWidth, height: height), group: owner.id))
                    paneStart = (owner.id, y)
                    lastBottom = y + height
                    y += height + m.rowSpacing
                    if !owner.isCollapsed { lineStart = (owner.id, y) }
                }
            }
            if owner?.isCollapsed == true { continue }
            let indent = owner != nil && !iconsOnly ? m.groupIndent : 0
            let frame = CGRect(x: m.padding + indent, y: y, width: max(0, rowWidth - indent), height: m.rowHeight)
            rows.append(Row(kind: .tab(tab.id), frame: frame, group: owner?.id, index: index))
            lastBottom = frame.maxY
            y += m.rowHeight + m.rowSpacing
        }
        endLine()
        groupLines = lines
        groupPanes = panes
        return y
    }

    // MARK: Lookups

    /// The row under `point` (content coordinates): a tile or a row whose band holds `point.y`.
    public func row(at point: CGPoint) -> Row? {
        if unpinnedStart > 0 {
            let lastPinned = rows[unpinnedStart - 1]
            if point.y < lastPinned.frame.maxY {
                for index in 0..<unpinnedStart {
                    let row = rows[index]
                    if case .pinned = row.kind, row.frame.contains(point) { return row }
                }
                return nil
            }
        }
        guard point.x >= 0, point.x < width, unpinnedStart < rows.count else { return nil }
        var low = unpinnedStart
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].frame.maxY <= point.y {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < rows.count else { return nil }
        let row = rows[low]
        guard row.kind != .separator, point.y >= row.frame.minY, point.y < row.frame.maxY else { return nil }
        return row
    }

    public func frame(of id: TabID) -> CGRect? {
        rows.first { $0.kind == .tab(id) || $0.kind == .pinned(id) }?.frame
    }

    // MARK: Drop slots

    /// Where tab `dragged` lands for the pointer at `point`. A pinned tab stays among the pinned tiles
    /// and any other tab among the unpinned rows. Over a group's tab or the lower half of its open
    /// header the slot is in that group; between a group's last tab and the next row it is in the
    /// group while the pointer is over that last tab, outside it below.
    public func slot(at point: CGPoint, dragging dragged: TabItem) -> Slot {
        dragged.isPinned ? pinnedSlot(at: point) : unpinnedSlot(at: point)
    }

    private func pinnedSlot(at point: CGPoint) -> Slot {
        let mark: CGFloat = 2
        let vertical = pinnedColumns > 1
        var lastFrame: CGRect?
        for idx in 0..<pinnedCount {
            let tile = rows[idx]
            let f = tile.frame
            lastFrame = f
            let before = point.y < f.minY || (point.y <= f.maxY && (vertical ? point.x < f.midX : point.y < f.midY))
            guard before, let index = tile.index else { continue }
            let indicator = vertical ? CGRect(x: f.minX - (metrics.tileSpacing + mark) / 2, y: f.minY, width: mark, height: f.height)
                : CGRect(x: f.minX, y: f.minY - (metrics.tileSpacing + mark) / 2, width: f.width, height: mark)
            return Slot(index: index, group: nil, indicator: indicator)
        }
        guard let f = lastFrame else { return Slot(index: 0, group: nil, indicator: .zero) }
        let indicator = vertical ? CGRect(x: f.maxX + (metrics.tileSpacing - mark) / 2, y: f.minY, width: mark, height: f.height)
            : CGRect(x: f.minX, y: f.maxY + (metrics.tileSpacing - mark) / 2, width: f.width, height: mark)
        return Slot(index: pinnedCount, group: nil, indicator: indicator)
    }

    private func unpinnedSlot(at point: CGPoint) -> Slot {
        let gap = metrics.rowSpacing
        func above(_ f: CGRect) -> CGRect { CGRect(x: f.minX, y: f.minY - (gap + 2) / 2, width: f.width, height: 2) }
        func below(_ f: CGRect) -> CGRect { CGRect(x: f.minX, y: f.maxY + (gap - 2) / 2, width: f.width, height: 2) }
        var lastCandidateFrame: CGRect?
        let rowCount = rows.count
        var rowIdx = unpinnedStart
        while rowIdx < rowCount {
            let row = rows[rowIdx]
            let f = row.frame
            switch row.kind {
            case .groupHeader(let id):
                lastCandidateFrame = f
                if point.y < f.maxY + gap, let first = tabs.firstIndex(where: { $0.groupID == id && !$0.isPinned }) {
                    if point.y < f.midY { return Slot(index: first, group: nil, indicator: above(f)) }
                    let open = group(id)?.isCollapsed == false
                    if open {
                        let mark = below(f)
                        return Slot(index: first, group: id, indicator: CGRect(x: mark.minX + metrics.groupIndent, y: mark.minY,
                                                                               width: max(0, mark.width - metrics.groupIndent), height: mark.height))
                    }
                }
            case .tab:
                lastCandidateFrame = f
                if let index = row.index {
                    if point.y < f.midY { return Slot(index: index, group: row.group, indicator: above(f)) }
                    // The last shown tab of a group: the pointer still over it drops at the group's end.
                    if let group = row.group, point.y <= f.maxY + gap / 2 {
                        var nextCandidate: Row?
                        var look = rowIdx + 1
                        while look < rowCount {
                            let candidate = rows[look]
                            switch candidate.kind {
                            case .tab, .groupHeader:
                                nextCandidate = candidate
                                look = rowCount
                            default:
                                look += 1
                            }
                        }
                        if nextCandidate?.group != group || nextCandidate.map({ if case .groupHeader = $0.kind { true } else { false } }) == true {
                            return Slot(index: index + 1, group: group, indicator: below(f))
                        }
                    }
                }
            default:
                break
            }
            rowIdx += 1
        }
        // Past every row: the end, outside every group.
        let end = tabs.isEmpty ? 0 : tabs.count
        let indicator = lastCandidateFrame.map { frame in
            CGRect(x: metrics.padding, y: frame.maxY + (gap - 2) / 2, width: rowWidth, height: 2)
        } ?? CGRect(x: metrics.padding, y: metrics.verticalPadding, width: rowWidth, height: 2)
        return Slot(index: max(end, pinnedCount), group: nil, indicator: indicator)
    }
}
