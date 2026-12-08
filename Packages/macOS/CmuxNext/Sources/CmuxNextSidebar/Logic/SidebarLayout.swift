public import CoreGraphics
import Accelerate
import Foundation

/// Flattened sidebar: rows with frames, plus the live gap when dragging.
public nonisolated struct SidebarLayout: Hashable, Sendable {
    public private(set) var rows: [SidebarRow]
    /// Key to row index, so lookups stay O(1) with 10,000 workspaces, and a fold's splice rehashes no row.
    private var index: SidebarLayoutKeyIndex
    public var totalHeight: CGFloat
    /// Top of the open gap, if any.
    public var gapY: CGFloat?
    /// Height of the visible gap placeholder.
    public var gapHeight: CGFloat
    /// How far the gap pushes following rows down (height plus spacing).
    /// Pass this to `DropResolver.baseY(forDisplayY:gapY:gapHeight:)`.
    public var gapShift: CGFloat
    /// The spacing between consecutive rows. Hit testing gives it to the
    /// rows on either side, so rows tile and the pointer is never between
    /// two of them (Leo 2026-10-13: the hover flickered off in the gaps).
    public var rowSpacing: CGFloat = 0
    /// The session tree's Pinned chats (`SidebarChatHistoryState.pinnedHeight`): where the block
    /// starts, above the workspaces; nil without one. No row: the list draws the block itself.
    public var pinnedChatsY: CGFloat?
    /// The Earlier chats block's top, under the workspaces; nil without one.
    public var earlierChatsY: CGFloat?
    /// The Rust handle that holds these rows too (``SidebarLayoutHandle``), made at the first splice after `make` and
    /// shared by this value's copies; nil before one. How splices are answered: no part of `==` or the hash.
    var handle: SidebarLayoutHandle?
    /// The handle's token for exactly these rows; 0 when it holds other rows (another copy's, or these before a
    /// change it was not told of) and the next splice seeds it again.
    var token: UInt64 = 0

    public init(rows: [SidebarRow], totalHeight: CGFloat, gapY: CGFloat?, gapHeight: CGFloat, gapShift: CGFloat) {
        self.rows = rows
        self.totalHeight = totalHeight
        self.gapY = gapY
        self.gapHeight = gapHeight
        self.gapShift = gapShift
        self.index = SidebarLayoutKeyIndex(rows: rows)
    }

    /// Made per use: a layout carries its handle, so none is shared through a stored value.
    public static var empty: SidebarLayout { SidebarLayout(rows: [], totalHeight: 0, gapY: nil, gapHeight: 0, gapShift: 0) }

    public func row(for key: SidebarRowKey) -> SidebarRow? { index.position(of: key).map { rows[$0] } }

    /// The position of `key`'s row in `rows`, or nil.
    func position(of key: SidebarRowKey) -> Int? { index.position(of: key) }

    /// Replaces `rows[range]` with `new` and moves every row after them by `dy` (a group's fold,
    /// `folding`): the cost is the replaced rows plus one move per later row; no key is hashed again.
    ///
    /// The handle is not told (a drag's look, a group drag's gap): `SidebarLayoutChange` is the one caller that keeps it.
    mutating func replaceRows(_ range: Range<Int>, with new: [SidebarRow], shiftingFollowingBy dy: CGFloat) {
        token = 0
        rows.replaceSubrange(range, with: new)
        if dy != 0 {
            Self.shiftY(of: &rows, from: range.lowerBound + new.count, by: dy)
            totalHeight += dy
        }
        index.splice(start: range.lowerBound, removed: range.count, inserted: new.map(\.key), rows: rows)
    }

    /// Moves the y of `rows[start...]` by `dy`: one strided vector add over the rows' `y` field (no row is
    /// copied), so a fold at 10,000 workspaces moves the rows below it in microseconds; a plain loop without it.
    private static func shiftY(of rows: inout [SidebarRow], from start: Int, by dy: CGFloat) {
        let count = rows.count - start
        guard count > 0 else { return }
        let stride = MemoryLayout<SidebarRow>.stride
        guard CGFloat.NativeType.self == Double.self, let offset = MemoryLayout<SidebarRow>.offset(of: \SidebarRow.y),
              stride % MemoryLayout<Double>.stride == 0, offset % MemoryLayout<Double>.alignment == 0 else {
            for i in start..<rows.count { rows[i].y += dy }
            return
        }
        var add = Double(dy)
        rows.withUnsafeMutableBytes { bytes in
            // crash-allow: `y` is a stored CGFloat (Double) at `offset` in each row, rows are `stride` bytes apart,
            // and the buffer holds `rows.count` rows; the add writes only those `count` doubles.
            guard let base = bytes.baseAddress else { return }
            let first = (base + start * stride + offset).assumingMemoryBound(to: Double.self)
            vDSP_vsaddD(first, vDSP_Stride(stride / MemoryLayout<Double>.stride), &add, first,
                        vDSP_Stride(stride / MemoryLayout<Double>.stride), vDSP_Length(count))
        }
    }

    /// Gives the workspace row at `position` new content of a new height (a row update that changed its height) and moves
    /// every row after it by the difference: one vector add of their y, as a fold; no row is built again and no key is
    /// hashed again, so the cost is the same at 100 rows as at 10,000.
    ///
    /// The handle follows with two numbers (`cmux_sidebar_layout_resize`): a height change seeds nothing again.
    mutating func resizeRow(at position: Int, to height: CGFloat, content: WorkspaceRowContent) {
        if !rows[position].sharesTreePlace(with: content) { token = 0 }
        let dy = height - rows[position].height
        rows[position].height = height
        rows[position].content = content
        guard dy != 0 else { return }
        Self.shiftY(of: &rows, from: position + 1, by: dy)
        totalHeight += dy
        if let handle, token != 0 { token = handle.resize(token: token, position: position, height: height) }
    }

    /// Replaces the row at `position` with `row` of the same key and frame (a header's fold flag).
    mutating func setRow(_ row: SidebarRow, at position: Int) {
        token = 0
        rows[position] = row
    }

    /// Changes `rows[range]` in place, keys and frames kept (a splice's renumbering of the rows after it): no row is copied.
    mutating func updateRows(_ range: Range<Int>, _ change: (inout SidebarRow) -> Void) {
        token = 0
        for i in range { change(&rows[i]) }
    }

    // Equal layouts draw the same: the key index is how lookups are found, not what is drawn.
    public static func == (lhs: SidebarLayout, rhs: SidebarLayout) -> Bool {
        lhs.rows == rhs.rows && lhs.totalHeight == rhs.totalHeight && lhs.gapY == rhs.gapY && lhs.gapHeight == rhs.gapHeight
            && lhs.gapShift == rhs.gapShift && lhs.rowSpacing == rhs.rowSpacing
            && lhs.pinnedChatsY == rhs.pinnedChatsY && lhs.earlierChatsY == rhs.earlierChatsY
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rows)
        hasher.combine(totalHeight)
        hasher.combine(gapY)
        hasher.combine(gapHeight)
        hasher.combine(gapShift)
        hasher.combine(rowSpacing)
        hasher.combine(pinnedChatsY)
        hasher.combine(earlierChatsY)
    }

    /// Replaces a workspace row's content in place, keeping its frame
    /// (a row update whose height is unchanged, `SidebarListView.patchRows`). The handle keeps its token unless the
    /// row's place in the session tree changed (`sharesTreePlace`): that is all a rule reads of a drawn row's content.
    mutating func setContent(_ content: WorkspaceRowContent, for key: SidebarRowKey) {
        guard let i = index.position(of: key) else { return }
        if !rows[i].sharesTreePlace(with: content) { token = 0 }
        rows[i].content = content
    }

    public static func make(
        sections: [SidebarSection],
        metrics base: SidebarLayoutMetrics,
        options o: SidebarLayoutOptions = SidebarLayoutOptions()
    ) -> SidebarLayout {
        if o.hidesWorkspaces { return .empty }
        // The rows come from Rust (`sidebar_layout_engine` rule `make_packed`, `SidebarLayout+Rust`); a refused request
        // draws nothing rather than a layout that disagrees with the model.
        guard let layout = rustLayout(sections: sections, metrics: base, options: o) else { return .empty }
        SidebarPerfCounters.add(.layoutRows, layout.rows.count)
        return layout
    }
}
