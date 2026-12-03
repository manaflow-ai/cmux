public import CoreGraphics

/// Directional pane navigation over computed frames, with focus history
/// (plans/cmux-next/focus.md section 4a). The rule is Rust's
/// (`layout_pane_neighbor` of `cmux_layout_reducer_json`, cmux-layout-reducer
/// pane_focus.rs, with its tests and `schemas/pane-focus-neighbor/vectors.json`,
/// the answers the Swift rule it replaces gave): this sends the rows and maps
/// the answer back to a pane id.
public nonisolated enum FocusNavigation {
    /// The pane `direction` of `pane`.
    ///
    /// Candidates lie entirely past the source edge. The adjacent ones are
    /// those that overlap the source on the perpendicular axis at the
    /// smallest distance. Among them the most recently focused
    /// wins (`recency`, newest first); without history the largest overlap, then
    /// the nearest center, then the top-left one. When no candidate overlaps,
    /// the nearest edge, then the nearest center.
    ///
    /// `columns` (column strip mode, panes per column) makes a move into
    /// another column land on that column's most recently focused pane,
    /// wherever it sits in the column (each column keeps an active tile).
    public static func neighbor(
        of pane: PaneID,
        direction: LayoutDirection,
        frames: [PaneID: CGRect],
        recency: [PaneID] = [],
        columns: [[PaneID]] = []
    ) -> PaneID? {
        guard frames[pane] != nil else { return nil }
        // One row per pane with a frame or a column; `order` is its id's place among the ids in text order.
        var ids = Set(frames.keys)
        for column in columns { ids.formUnion(column) }
        let sorted = ids.sorted { $0.rawValue < $1.rawValue }
        guard let source = sorted.firstIndex(of: pane) else { return nil }
        var recencyPlace: [PaneID: Int] = [:]
        for (place, id) in recency.enumerated() where recencyPlace[id] == nil { recencyPlace[id] = place }
        var columnOf: [PaneID: Int] = [:]
        for (index, column) in columns.enumerated() { for id in column where columnOf[id] == nil { columnOf[id] = index } }
        let rows = sorted.enumerated().map { order, id in
            Row(frame: frames[id].map(Frame.init), column: columnOf[id], recency: recencyPlace[id], order: order)
        }
        let reply: Reply? = LayoutRules.call("layout_pane_neighbor", Request(panes: rows, source: source, direction: direction.wire))
        guard let index = reply?.index, sorted.indices.contains(index) else { return nil }
        return sorted[index]
    }

    /// The member of `panes` that comes first in `recency` (newest first).
    public static func mostRecent(_ panes: [PaneID], recency: [PaneID]) -> PaneID? {
        let members = Set(panes)
        return recency.first { members.contains($0) }
    }

    private struct Frame: Encodable {
        let x, y, w, h: Double
        init(_ rect: CGRect) {
            let rect = rect.standardized
            (x, y, w, h) = (rect.minX, rect.minY, rect.width, rect.height)
        }
    }

    private struct Row: Encodable {
        let frame: Frame?
        let column: Int?
        let recency: Int?
        let order: Int
    }

    private struct Request: Encodable {
        let panes: [Row]
        let source: Int
        let direction: String
    }

    private struct Reply: Decodable {
        let index: Int?
    }
}

private extension LayoutDirection {
    nonisolated var wire: String {
        switch self {
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        }
    }
}
