import CmuxMetalListCore
import CmuxNextDesign
import CoreGraphics

/// One row of the sidebar as the Metal list holds it: where today's row view would stand and how much of the list it
/// takes, never what it shows. The drawing reads the live row and model when the row lays out
/// (`SidebarMetalPresenter`), as today's views do when they configure; a content change reaches the list as that row's
/// invalidation (`SidebarMetalList.rowChanged`), a structural change as a new snapshot whose rows compare by this.
nonisolated struct SidebarMetalRow: Hashable, Sendable {
    var key: SidebarRowKey
    /// The layout row with its y and its sibling indices taken out: a row moved by an insert, a removal or a pin above
    /// it keeps its cached drawing. No row view draws from the indices (they place drops); the drawing configures from
    /// the list's live row (`SidebarMetalList.draw`).
    var row: SidebarRow
    /// Today's row view frame (`SidebarListView.frame(for:)`), x in the list and y from the row's own top.
    var frame: CGRect
    /// From the row's top to the next row's top (the list's spacing and section gaps included): the Metal row's height,
    /// so every row stands at the y today's layout gives it.
    var slot: CGFloat
    /// The group line slices this row's slot holds, in the list's coordinates relative to the row's top.
    var lines: [SidebarMetalLineSlice] = []

    init(layoutRow: SidebarRow, frame: CGRect, slot: CGFloat) {
        key = layoutRow.key
        var row = layoutRow
        row.y = 0
        // Every row after a pin or an insert changes index: with them in the hash, each such change laid out every row on
        // screen again (n5000 pin: main thread 60 ms per frame at p95 against 24 ms for today's views; cmux23).
        row.siblingIndex = 0
        row.parentIndex = nil
        self.row = row
        self.frame = CGRect(x: frame.minX, y: frame.minY - layoutRow.y, width: frame.width, height: frame.height)
        self.slot = slot
    }

    /// The Metal list's id of a row key: short for the common rows, readable for the rest.
    static func id(_ key: SidebarRowKey) -> String {
        switch key {
        case let .workspace(id): "w:" + id.rawValue
        case let .group(id): "g:" + id.rawValue
        default: String(describing: key)
        }
    }

    /// The presenter's row kinds (`ListRow.kind`).
    static func kind(_ key: SidebarRowKey) -> Int {
        switch key {
        case .workspace: 0
        case .group: 1
        case .section: 2
        case .block: 3
        case .item: 4
        default: 5
        }
    }
}

/// The part of one group's members' line (`SidebarGroupLine`) that crosses a row's slot.
nonisolated struct SidebarMetalLineSlice: Hashable, Sendable {
    /// The whole line's frame relative to the row's top (it runs past the slot; the row clips it to its slot).
    var frame: CGRect
    var group: GroupID
    var color: GroupTint
    var background: SidebarGroupBackgroundStyle
    var level: Int
    var isBlock: Bool
    /// A block's rail, drawn as its own line over the rows (`SidebarGroupLine.blockRailLine`).
    var isBlockRail = false

    init(_ line: SidebarGroupLine, rowY: CGFloat, isBlockRail: Bool = false) {
        frame = line.frame.offsetBy(dx: 0, dy: -rowY)
        group = line.group
        color = line.color
        background = line.background
        level = line.level
        isBlock = line.isBlock
        self.isBlockRail = isBlockRail
    }

    var line: SidebarGroupLine {
        SidebarGroupLine(group: group, frame: CGRect(origin: .zero, size: frame.size), color: color, background: background,
                         level: level, isBlock: isBlock)
    }
}
