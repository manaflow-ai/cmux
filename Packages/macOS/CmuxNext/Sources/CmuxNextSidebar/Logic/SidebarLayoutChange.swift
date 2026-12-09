import CmuxNextCompat
import CoreGraphics
import Foundation

/// One splice of a ``SidebarLayout`` through its layout handle (``SidebarLayoutHandle``): the change crosses with its
/// own rows (`Insert`, `Remove`, `Fold`: the JSON of `cmux_layout_reducer::sidebar_layout_state::Op`), the rule runs
/// in Rust on the rows the handle holds, and the answer is a delta the layout follows with `replaceRows`,
/// `updateRows` and `setRow`. The rows come out as `SidebarLayout.make` lays out the new sections, or the splice is
/// refused and the list lays out in full, exactly as when every row of the section crossed.
///
/// What crosses for one change, at 200 rows as at 15,000: an insert its row and the one to three nodes the rule
/// reads; a close its row; a fold its group and members. A seed (every row, as bytes, no JSON) crosses once after a
/// full layout, at the first splice, and again only when the handle holds other rows than this layout's.
nonisolated struct SidebarLayoutChange {
    /// The list's metrics (`options` resolves them, as in `make`) and the options the layout was made with.
    var metrics: SidebarLayoutMetrics
    var options: SidebarLayoutOptions

    /// A section as a loose row's rule reads it: its kind and how many nodes it lists, never the nodes.
    struct Shell: Encodable {
        var kind: SidebarSection.Kind
        var nodeCount: Int

        init(_ section: SidebarSection) { (kind, nodeCount) = (section.kind, section.nodes.count) }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: SidebarLayoutWire.Tag.self)
            try SidebarLayoutWire.encode(kind, to: &c)
            try c.encode(nodeCount, forKey: "nodeCount")
        }
    }

    /// A workspace as a splice's rule reads it: its id, whether it folds, its row's height and chevron.
    struct RowRef: Encodable {
        var id: String, done, archived: Bool, height: CGFloat, treeFold: SidebarTreeFold?

        init(_ ws: SidebarWorkspace, height: CGFloat = 0, treeFold: SidebarTreeFold? = nil) {
            (id, done, archived) = (ws.id.rawValue, ws.taskStatus == .done, ws.isArchived)
            (self.height, self.treeFold) = (height, treeFold)
        }
    }

    /// A node beside the new row: its kind and id, and whether it folds. No member, no height, no content.
    struct Neighbour: Encodable {
        struct ID: Encodable { var id: String }
        struct Node: Encodable { var workspace: RowRef?, group: ID?, item: SidebarLayoutWire.Item? }
        var index: Int, node: Node

        init(_ index: Int, _ node: SidebarNode) {
            self.index = index
            switch node {
            case let .workspace(ws): self.node = Node(workspace: RowRef(ws))
            case let .group(group): self.node = Node(group: ID(id: group.id.rawValue))
            case let .item(item): self.node = Node(item: .init(id: item.id, archived: item.isArchived))
            }
        }
    }

    struct Insert: Encodable {
        var op = "insert"
        var section: Shell
        var node: Int
        var workspace: RowRef
        var nodes: [Neighbour]
        var pending: [Int]
        var active: String?
        /// Whether the session tree's keycaps are shown: under the tree the rule splices only without them, and
        /// refuses a caller that does not say. Saying also asks for the delta's part of earlier rows (`follow`).
        var keycaps: Bool
    }

    struct Remove: Encodable {
        var op = "remove"
        var section: Shell
        var node: Int
        var workspace: RowRef
        var active: String?
        /// As `Insert.keycaps`.
        var keycaps: Bool
    }

    struct Fold: Encodable {
        var op = "fold"
        var group: SidebarLayoutWire.Group
        var collapsed: Bool
        var section: SidebarLayoutWire.Section
        var active: String?
    }

    /// Applies `op` to `layout` through its handle. `sent` counts the rows and nodes `op` carries; `content` gives a
    /// row the change makes its content. False (`layout` unchanged) when the rule refuses or the reducer fails: the
    /// list lays out in full. Runs to its end in the caller's turn. `earlier`: `op` says its keycaps (an insert or a
    /// removal), so the delta ends with the rows above the change that it renumbered.
    func apply(_ op: some Encodable, rows sent: Int, earlier: Bool = false, to layout: inout SidebarLayout,
               content: (WorkspaceID) -> WorkspaceRowContent?) -> Bool {
        layout.materializeProjectedGeometry()
        guard let request = try? JSONEncoder().encode(op) else { return false }
        let handle = layout.handle ?? SidebarLayoutHandle()
        layout.handle = handle
        // Twice: a handle that holds other rows (a copy's, or these before a change it was not told of) takes these
        // once, then answers.
        for _ in 0..<2 {
            if layout.token == 0 {
                layout.token = handle.seed(layout)
                guard layout.token != 0 else { return false }
            }
            var followed = false
            let outcome = handle.apply(token: layout.token, request: request, rows: sent, metrics: metrics, options: options) { delta, next in
                followed = Self.follow(delta, earlier: earlier, in: &layout, content: content)
                // A delta this layout could not follow: the handle moved on alone, so the next splice seeds.
                layout.token = followed ? next : 0
            }
            switch outcome {
            case .applied: return followed
            case .refused: return false
            case .failed:
                layout.token = 0
                return false
            case .stale: layout.token = 0
            }
        }
        return false
    }

    /// Follows one delta (`sidebar_layout_state`'s byte form): `removed` rows at `at` replaced with the rows it
    /// carries, the rows after them moved by `dy`, the `renumbered` rows right after those given their node indices,
    /// and the header row its count and fold flag. With `earlier` one more part follows: the rows above the change whose
    /// node indices moved with it, each by its position (under the session tree a sub-session draws under its parent,
    /// so a later node's row can stand above). Everything is read and checked against `layout` before a row changes;
    /// false leaves `layout` as it was.
    private static func follow(_ delta: UnsafeRawBufferPointer, earlier: Bool, in layout: inout SidebarLayout,
                               content: (WorkspaceID) -> WorkspaceRowContent?) -> Bool {
        var reader = SidebarLayoutBytes.Reader(delta)
        guard let at = reader.u32(), let removed = reader.u32(), let inserted = reader.u32(), let dy = reader.f64(),
              let total = reader.f64(), let count = reader.u32(), let header = reader.i32(), let childCount = reader.u32(),
              let collapsed = reader.u8(), let renumbered = reader.u32() else { return false }
        let indices = reader.offset
        guard reader.skip(renumbered * 8), let rows = reader.rows(inserted, content: content) else { return false }
        var above: [(at: Int, sibling: Int, parent: Int)] = []
        if earlier {
            guard let moved = reader.u32(), moved <= at else { return false }
            for _ in 0..<moved {
                guard let position = reader.u32(), position < at, let sibling = reader.u32(), let parent = reader.i32() else { return false }
                above.append((position, sibling, parent))
            }
        }
        guard reader.isAtEnd, at + removed <= layout.rows.count, layout.rows.count - removed + inserted == count,
              at + inserted + renumbered <= count, header < count, abs(layout.totalHeight + dy - total) < 0.001 else { return false }
        layout.replaceRows(at..<at + removed, with: rows, shiftingFollowingBy: dy)
        if renumbered > 0 {
            // Two integers a row, read in place: the section's later rows count the node that came or went.
            var numbers = SidebarLayoutBytes.Reader(delta, at: indices)
            layout.updateRows(at + inserted..<at + inserted + renumbered) { row in
                guard let sibling = numbers.u32(), let parent = numbers.i32() else { return }
                row.siblingIndex = sibling
                row.parentIndex = parent < 0 ? nil : parent
            }
        }
        for row in above {
            layout.updateRows(row.at..<row.at + 1) { ($0.siblingIndex, $0.parentIndex) = (row.sibling, row.parent < 0 ? nil : row.parent) }
        }
        if header >= 0 {
            var row = layout.rows[header]
            (row.childCount, row.isCollapsed) = (childCount, collapsed != 0)
            layout.setRow(row, at: header)
        }
        SidebarPerfCounters.add(.layoutRowsRead, rows.count)
        BridgeByteMeter.record(SidebarLayoutCrossing.opRows, sent: 0, received: rows.count)
        return true
    }
}
