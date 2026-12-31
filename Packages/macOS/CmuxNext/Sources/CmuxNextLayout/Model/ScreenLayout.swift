/// One scrollable column. Its width is a fraction of the viewport.
private nonisolated func isProvisionalLayoutID(_ rawValue: String, prefix: String) -> Bool {
    guard rawValue.hasPrefix(prefix), let handle = UInt64(rawValue.dropFirst(prefix.count)) else { return false }
    return handle >= (UInt64(1) << 62)
}

nonisolated extension ColumnID {
    var isProvisional: Bool { isProvisionalLayoutID(rawValue, prefix: "column:") }
}

nonisolated extension RowID {
    var isProvisional: Bool { isProvisionalLayoutID(rawValue, prefix: "row:") }
}

public nonisolated struct LayoutColumn: Hashable, Sendable, Identifiable, Codable {
    public var id: ColumnID
    /// Fraction of the viewport width, 0.1...1.0 (daemon `set-viewport-pane-width`).
    public var width: Double
    /// Every pane of the column. With `rows`, the daemon's compat chain
    /// (rows folded into vertical splits), which pane and split queries
    /// read; geometry lays out `rows` instead.
    public var root: SplitNode
    /// Pinned to a viewport edge (daemon `columns[].dock`); nil scrolls.
    public var dock: DockColumn?
    /// The column's rows, top to bottom (`rows-v1`, plans/cmux-next/rows.md);
    /// empty for a column with one row, which is today's column.
    public var rows: [LayoutRow]

    public init(id: ColumnID, width: Double = ColumnWidthPreset.defaultWidth, root: SplitNode, dock: DockColumn? = nil,
                rows: [LayoutRow] = []) {
        self.id = id
        self.width = width
        self.root = root
        self.dock = dock
        self.rows = rows
    }

    /// The JSON of `cmux_layout_reducer` `screen_layout`, which leaves out a column's empty `rows`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(ColumnID.self, forKey: .id), width: try c.decode(Double.self, forKey: .width),
                  root: try c.decode(SplitNode.self, forKey: .root), dock: try c.decodeIfPresent(DockColumn.self, forKey: .dock),
                  rows: try c.decodeIfPresent([LayoutRow].self, forKey: .rows) ?? [])
    }

    /// Two or more rows (a single row is the column's own tree).
    public var hasRows: Bool { rows.count > 1 }

    /// The row holding `pane`.
    public func row(containing pane: PaneID) -> LayoutRow? {
        rows.first { $0.root.contains(pane) }
    }

    /// The split trees the user sees: each row's, or the column's own. A
    /// row split of the compat chain is in none of them (the daemon refuses
    /// it, `row-split-compat-readonly`).
    public var trees: [SplitNode] { hasRows ? rows.map(\.root) : [root] }

    /// The tree holding `pane`: its row's, or the column's own.
    public func tree(containing pane: PaneID) -> SplitNode? {
        trees.first { $0.contains(pane) }
    }

    /// A copy with `split`'s ratio replaced in the tree and in every row.
    func settingRatio(_ ratio: Double, for split: SplitID) -> LayoutColumn {
        var column = self
        column.root = root.settingRatio(ratio, for: split)
        for index in column.rows.indices {
            column.rows[index].root = column.rows[index].root.settingRatio(ratio, for: split)
        }
        return column
    }

    /// Same rows with the same tree shapes; heights may differ. Allows provisional synthetic row ID handoff.
    func hasSameRows(as other: LayoutColumn) -> Bool {
        rows.count == other.rows.count && zip(rows, other.rows).allSatisfy { lhs, rhs in
            if lhs.id == rhs.id { return lhs.root.hasSameShape(as: rhs.root) }
            guard lhs.id.isProvisional || rhs.id.isProvisional else { return false }
            return Set(lhs.root.panes) == Set(rhs.root.panes) && lhs.root.hasSamePaneShape(as: rhs.root)
        }
    }
}

/// The content of one screen.
public nonisolated enum ScreenLayout: Hashable, Sendable {
    /// A normal tiled split tree filling the viewport.
    case splits(SplitNode)
    /// Horizontally scrollable columns, each owning a split tree.
    case columns([LayoutColumn])

    public var panes: [PaneID] {
        switch self {
        case let .splits(root): root.panes
        case let .columns(columns): columns.flatMap(\.root.panes)
        }
    }

    /// Panes in the order the user sees them: a docked column at its edge,
    /// whatever its place in `columns` (``visualColumns``). Focus Next Pane,
    /// Focus Pane 1…9 and Move Tab to Next Pane count in this order.
    public var visualPanes: [PaneID] {
        switch self {
        case let .splits(root): root.panes
        case .columns: visualColumns.flatMap(\.root.panes)
        }
    }

    public func contains(_ pane: PaneID) -> Bool {
        switch self {
        case let .splits(root): root.contains(pane)
        case let .columns(columns): columns.contains { $0.root.contains(pane) }
        }
    }

    public var columns: [LayoutColumn] {
        if case let .columns(columns) = self { return columns }
        return []
    }

    /// Columns in the order the user sees them: the left dock, the top dock,
    /// the scrolling strip, the bottom dock, the right dock
    /// (DockStripGeometry S1, S2; layout-model.md). Focus, close-focus and
    /// column navigation read this, so every dock stays reachable.
    public var visualColumns: [LayoutColumn] {
        let parts = DockStripGeometry.docks(columns)
        var result: [LayoutColumn] = []
        result.reserveCapacity(parts.scrolling.count + 4)
        if let left = parts.left { result.append(left) }
        if let top = parts.top { result.append(top) }
        result.append(contentsOf: parts.scrolling)
        if let bottom = parts.bottom { result.append(bottom) }
        if let right = parts.right { result.append(right) }
        return result
    }

    /// Leaf count without allocating a `[PaneID]` array.
    var paneCount: Int {
        switch self {
        case let .splits(root): root.paneCount
        case let .columns(columns): columns.reduce(0) { $0 + $1.root.paneCount }
        }
    }

    /// The column that contains `pane`, in columns mode.
    public func column(containing pane: PaneID) -> LayoutColumn? {
        columns.first { $0.root.contains(pane) }
    }

    /// The split tree that contains `split`.
    public func tree(containing split: SplitID) -> SplitNode? {
        switch self {
        case let .splits(root): root.node(for: split) == nil ? nil : root
        case let .columns(columns): columns.lazy.compactMap { $0.trees.first { $0.node(for: split) != nil } }.first
        }
    }

    public func ratio(of split: SplitID) -> Double? {
        switch self {
        case let .splits(root): root.ratio(of: split)
        case let .columns(columns): columns.lazy.compactMap { $0.root.ratio(of: split) }.first
        }
    }

    public func settingRatio(_ ratio: Double, for split: SplitID) -> ScreenLayout {
        switch self {
        case let .splits(root):
            return .splits(root.settingRatio(ratio, for: split))
        case let .columns(columns):
            return .columns(columns.map { $0.settingRatio(ratio, for: split) })
        }
    }

    /// Whether `next` lacks a pane this layout has: a close, or a pane moved off this screen (with no zoom or unzoom
    /// in the change, a close's grown pane draws nothing ahead: `PaneCommitSurface.commitWillResize(by:closing:ready:)`).
    public func losesPanes(to next: ScreenLayout) -> Bool {
        !Set(next.panes).isSuperset(of: panes)
    }

    /// Same panes, splits and columns in the same places; ratios and widths
    /// may differ. Treats provisional synthetic `ColumnID`/`RowID` (`>= 1 << 62`) handoffs preserving exact pane sets
    /// as the same structure so daemon echoes never cancel in-flight commit motion.
    public func hasSameStructure(as other: ScreenLayout) -> Bool {
        switch (self, other) {
        case let (.splits(x), .splits(y)):
            return x.hasSameShape(as: y)
        case let (.columns(x), .columns(y)):
            return x.count == y.count && zip(x, y).allSatisfy { lhs, rhs in
                let provisional = lhs.id.isProvisional || rhs.id.isProvisional
                let sameID = lhs.id == rhs.id || (provisional && Set(lhs.root.panes) == Set(rhs.root.panes))
                let sameRoot = (lhs.hasRows && rhs.hasRows) || lhs.root.hasSameShape(as: rhs.root)
                    || (provisional && lhs.root.hasSamePaneShape(as: rhs.root))
                return sameID && lhs.dock == rhs.dock && sameRoot && lhs.hasSameRows(as: rhs)
            }
        default:
            return false
        }
    }

    /// Same mode, docks, column/row slot pane sets, and leaf/axis shape, ignoring `ColumnID`/`RowID`/`SplitID` renames.
    func hasSamePaneSlots(as other: ScreenLayout) -> Bool {
        switch (self, other) {
        case let (.splits(x), .splits(y)):
            return x.hasSamePaneShape(as: y)
        case let (.columns(x), .columns(y)):
            return x.count == y.count && zip(x, y).allSatisfy { lhs, rhs in
                guard lhs.dock == rhs.dock,
                      Set(lhs.root.panes) == Set(rhs.root.panes),
                      lhs.rows.count == rhs.rows.count else { return false }
                if lhs.hasRows {
                    return zip(lhs.rows, rhs.rows).allSatisfy {
                        Set($0.root.panes) == Set($1.root.panes) && $0.root.hasSamePaneShape(as: $1.root)
                    }
                }
                return lhs.root.hasSamePaneShape(as: rhs.root)
            }
        default:
            return false
        }
    }

    public func settingWidth(_ width: Double, for column: ColumnID) -> ScreenLayout {
        guard case let .columns(columns) = self else { return self }
        return .columns(columns.map { entry in
            guard entry.id == column else { return entry }
            var entry = entry
            entry.width = width
            return entry
        })
    }

    /// A copy with the named rows of `column` at new heights (a row divider
    /// drag's local preview; never model state).
    public func settingRowHeights(_ heights: [RowHeight], for column: ColumnID) -> ScreenLayout {
        guard case let .columns(columns) = self else { return self }
        let byRow = Dictionary(heights.map { ($0.row, $0.height) }, uniquingKeysWith: { _, new in new })
        return .columns(columns.map { entry in
            guard entry.id == column else { return entry }
            var entry = entry
            for index in entry.rows.indices { entry.rows[index].height = byRow[entry.rows[index].id] ?? entry.rows[index].height }
            return entry
        })
    }

    /// A copy with `column` made docked (or scrolling for nil), keeping the
    /// daemon's rules: another column on the same edge scrolls again.
    public func settingDock(_ dock: DockColumn?, for column: ColumnID) -> ScreenLayout {
        guard case let .columns(columns) = self else { return self }
        return .columns(columns.map { entry in
            var entry = entry
            if entry.id == column {
                entry.dock = dock
            } else if let dock, entry.dock?.edge == dock.edge {
                entry.dock = nil
            }
            return entry
        })
    }
}

/// One screen of a workspace.
public nonisolated struct LayoutScreen: Hashable, Sendable, Identifiable {
    public var id: ScreenID
    public var name: String
    public var layout: ScreenLayout
    /// The layout is one zoomed pane; the screen's other panes are hidden, not closed.
    public var zoomed: Bool
    /// The zoom is a page that takes the whole window (its fullscreen), not a zoom the person asked for: the other
    /// panes step aside with no dim.
    public var presented = false
    /// Splits whose divider draws no line (Hide Divider); they still drag and still have their menu.
    public var hiddenDividers: Set<SplitID>
    /// The screen's floating panes, back to front. `layout` is the tiled layout: it has none of them.
    public var floating: [LayoutFloatingPane]
    /// Daemon-live panes hidden behind a zoom (`zoomed == true`); nil when unzoomed or in synthetic tests.
    /// Used to evict retired zoom-covered hosts immediately if a covered pane closes while zoomed.
    public var coveredPanes: Set<PaneID>?

    public init(id: ScreenID, name: String, layout: ScreenLayout, zoomed: Bool = false, hiddenDividers: Set<SplitID> = [],
                floating: [LayoutFloatingPane] = [], coveredPanes: Set<PaneID>? = nil) {
        self.id = id
        self.name = name
        self.layout = layout
        self.zoomed = zoomed
        self.hiddenDividers = hiddenDividers
        self.floating = floating
        self.coveredPanes = coveredPanes
    }

    /// Every pane of the screen: the tiled panes, then the floating panes back to front.
    public var panes: [PaneID] { floating.isEmpty ? layout.panes : layout.panes + floating.map(\.pane) }

    /// Panes in the order the user sees them (``ScreenLayout/visualPanes``), then the floating panes back to front.
    public var visualPanes: [PaneID] { floating.isEmpty ? layout.visualPanes : layout.visualPanes + floating.map(\.pane) }

    /// Whether `pane` is a pane of the screen, tiled or floating.
    public func contains(_ pane: PaneID) -> Bool { layout.contains(pane) || floating.contains { $0.pane == pane } }

    /// Whether `pane` floats on the screen.
    public func floats(_ pane: PaneID) -> Bool { floating.contains { $0.pane == pane } }

    /// The set of the screen's floating panes: a pane that comes or goes changes it, a new order of the same panes does not.
    var floatingPanes: Set<PaneID> { Set(floating.map(\.pane)) }

    /// Every screen is a column strip: a screen stored as one split tree is
    /// one implicit column holding that tree, with this id.
    public var implicitColumnID: ColumnID { ColumnID("implicit:\(id.rawValue)") }

    /// The column holding `pane`: a stored column, or the implicit column of
    /// a screen stored as one split tree.
    public func column(containing pane: PaneID) -> LayoutColumn? {
        switch layout {
        case let .splits(root): root.contains(pane) ? LayoutColumn(id: implicitColumnID, width: 1, root: root) : nil
        case .columns: layout.column(containing: pane)
        }
    }

    /// Whether `pane` is in an agent chat dock (a docked column with the ``DockRole/agentChat`` role): the daemon refuses
    /// every new pane there but Split Down (cmux-tui `ensure_pane_column_not_agent_chat`), so a split right of the chat
    /// opens as a new strip column right of the dock instead (#46926).
    public func inAgentChatDock(_ pane: PaneID) -> Bool {
        column(containing: pane)?.dock?.role == .agentChat
    }

    /// The column with `id`, including the implicit one.
    public func column(id: ColumnID) -> LayoutColumn? {
        switch layout {
        case let .splits(root): id == implicitColumnID ? LayoutColumn(id: id, width: 1, root: root) : nil
        case let .columns(columns): columns.first { $0.id == id }
        }
    }
}

extension LayoutScreen {
    /// What a sync from `old` to this screen springs for, the name of a spring's resize gesture (`ResizeStepTimes`):
    /// `zoom` (zoomed in or out), `split` (more panes), `close` (fewer) or `reflow` (the same panes, new sizes).
    var paneCount: Int { layout.paneCount + floating.count }

    func springCause(from old: LayoutScreen?) -> String {
        guard let old else { return "reflow" }
        if old.zoomed != zoomed { return "zoom" }
        let count = paneCount, oldCount = old.paneCount
        return count > oldCount ? "split" : count < oldCount ? "close" : "reflow"
    }
}
