import CoreGraphics
import Foundation

/// A dragged group's whole drag as pure geometry (plans/cmux-next/sidebar-owner.md, "Group drag: design for the
/// rewrite"; Lawrence 2026-10-23: "rethink from first principles").
///
/// At lift the list without the dragged group is laid out once: the *base*. Its top-level blocks (a group with
/// its members, subgroups and their rows; a loose workspace; a listed item; a section header)
/// are y ranges in that base. Nothing during the drag reads a drawn or animating frame.
///
/// - The card is the group cut to its header and three rows (``cardHeight(rows:top:full:maxRows:)``); the gap it
///   opens is that height plus the spacing to the next block (``gap``).
/// - The slot is a step function of the card's centre alone (``slot(cardCentre:)``): no current gap, no
///   direction, no hysteresis, so the same pointer always shows the same rows.
/// - The drawn list is one function of (base, slot): a row at or below the slot's top moves down by the gap,
///   every other row stays, and the dragged rows (hidden under the card) stand in the gap
///   (``layout(_:slot:)``). The landing frame is the slot's top (``top(of:)``) at the card's height, from the
///   same function, so a drop does not jump.
nonisolated struct SidebarGroupDragPlan: Sendable, Equatable {
    /// One top-level block of the base: its y range, its first row and the node index right after it.
    struct Block: Equatable, Sendable {
        /// The block's rows, top to bottom, in base coordinates.
        var range: ClosedRange<CGFloat>
        /// The block's first row: a top-level group's header, a loose workspace or item, a section header.
        var head: SidebarRow
        /// The node index right after the block: past a group's subgroups, which are nodes of the section too.
        var nextIndex: Int
        /// Where the block's first row is in the rows it was cut from (``blocks(of:from:)``).
        var row = 0
    }

    /// The base's blocks, top to bottom.
    let blocks: [Block]
    /// The lifted card's height (capped).
    let card: CGFloat
    /// The spacing the list keeps between the card and the block after it.
    let trail: CGFloat
    /// The spacing the list keeps between the block before the card and the card (the slot past the last block).
    let lead: CGFloat
    /// Where the group's top was at lift (base coordinates).
    let groupTop: CGFloat
    /// The slot the group came from: a drop there moves nothing.
    let origin: Int
    /// Which slots (0 through `blocks.count`) take the drop; the origin always does.
    let allowed: [Bool]
    /// The dragged rows (hidden under the card), y from the card's top.
    let carried: [SidebarRow]

    /// How far the open gap pushes the blocks at and below the slot.
    var gap: CGFloat { card + trail }

    /// The rows past the cap fade under a bottom edge this tall (at most a third of the card).
    static let fade: CGFloat = 16

    /// A plan over `blocks` (``blocks(of:)`` of the base) for a card `card` tall whose top was at `groupTop`.
    /// The origin and the accepted slots are the reducer's (`sidebar_group_drag`, op `make`).
    ///
    /// - Parameters:
    ///   - lead: The spacing above the card in the slot past the last block.
    ///   - trail: The spacing between the card and the block below it.
    ///   - allowed: Per slot (0 through `blocks.count`), whether a drop there is accepted; nil: every slot is.
    ///   - carried: The dragged rows, y from the card's top (they stand in the gap, inside the card).
    init(blocks: [Block], groupTop: CGFloat, card: CGFloat, lead: CGFloat, trail: CGFloat, allowed: [Bool]? = nil,
         carried: [SidebarRow] = []) {
        self.blocks = blocks
        self.carried = carried
        self.groupTop = groupTop
        self.card = card
        self.lead = lead
        self.trail = trail
        let wire = Wire.Plan(blocks: Wire.blocks(blocks), group_top: Double(groupTop), card: Double(card),
                             lead: Double(lead), trail: Double(trail), allowed: allowed, origin: 0)
        let made = Self.call(Wire.Make(blocks: wire.blocks, group_top: wire.group_top, card: wire.card,
                                       lead: wire.lead, trail: wire.trail, allowed: allowed), as: Wire.PlanReply.self)?.plan
        self.origin = made?.origin ?? 0
        self.allowed = made?.allowed ?? Array(repeating: true, count: blocks.count + 1)
    }

    /// A plan over a run of the base's blocks (`SidebarGroupDragSlots`): `blocks` and the slots around them as they
    /// are, with no origin of its own. `allowed`: per slot (0 through `blocks.count`); nil: every slot.
    init(window blocks: [Block], groupTop: CGFloat, card: CGFloat, lead: CGFloat, trail: CGFloat, allowed: [Bool]? = nil) {
        self.blocks = blocks
        self.carried = []
        self.groupTop = groupTop
        self.card = card
        self.lead = lead
        self.trail = trail
        self.origin = 0
        self.allowed = allowed ?? Array(repeating: true, count: blocks.count + 1)
    }

    /// The slot a card whose centre is at `centre` (list coordinates) takes.
    ///
    /// The card's centre in base space is its top (the gap the card stands in collapses to the slot's top): the
    /// slot is the number of blocks whose base midpoint is above it. A slot the drop cannot take gives the nearest
    /// one that can (the upper on a tie). The reducer decides (`sidebar_group_drag`, op `slot`).
    func slot(cardCentre centre: CGFloat) -> Int {
        Self.call(Wire.Slot(plan: wire, centre: Double(centre)), as: Wire.SlotReply.self)?.slot ?? origin
    }

    /// A whole group entering this list goes between top-level blocks. The section header is its first slot.
    static func externalDrop(at y: CGFloat, in blocks: [Block]) -> SidebarTabDrop? {
        guard let drop = call(Wire.Drop(blocks: Wire.blocks(blocks), y: Double(y)), as: Wire.DropReply.self)?.drop,
              blocks.indices.contains(drop.head) else { return nil }
        return .newWorkspace(section: blocks[drop.head].head.section, group: nil, index: drop.index)
    }

    /// The top of the card standing in `slot` (base and drawn coordinates: nothing above it moves).
    func top(of slot: Int) -> CGFloat {
        guard slot >= 0, let top = Self.call(Wire.Top(plan: wire, slot: slot), as: Wire.TopReply.self)?.top else {
            return groupTop
        }
        return CGFloat(top)
    }

    /// The list as drawn with the card in `slot`: `base` with every row at or below the slot's top moved down by
    /// the gap, and the dragged rows in the gap (a row past the cut stands at the card's bottom, under the card).
    /// The gap is marked (`gapY`, `gapShift`) for the drop probe; nothing draws in it but the card.
    func layout(_ base: SidebarLayout, slot: Int) -> SidebarLayout {
        Self.layout(base, top: top(of: slot), card: card, gap: gap, carried: carried)
    }

    /// ``layout(_:slot:)`` for a slot whose top is `slotTop`: `base` with a gap `gap` tall opened there for a card
    /// `card` tall and the `carried` rows in it.
    static func layout(_ base: SidebarLayout, top slotTop: CGFloat, card: CGFloat, gap: CGFloat, carried: [SidebarRow]) -> SidebarLayout {
        var layout = base
        let inGap = carried.map { row in
            var row = row
            row.y = slotTop + min(row.y, max(0, card - row.height))
            return row
        }
        // The first row at or below the slot's top: the base's rows are in y order.
        var (first, end) = (0, layout.rows.count)
        while first < end {
            let middle = (first + end) / 2
            if layout.rows[middle].y >= slotTop - 0.5 { end = middle } else { first = middle + 1 }
        }
        layout.replaceRows(first..<first, with: inGap, shiftingFollowingBy: gap)
        if let y = layout.pinnedChatsY, y >= slotTop - 0.5 { layout.pinnedChatsY = y + gap }
        if let y = layout.earlierChatsY, y >= slotTop - 0.5 { layout.earlierChatsY = y + gap }
        layout.gapY = slotTop
        layout.gapShift = gap
        layout.gapHeight = 0
        return layout
    }

    /// The lifted card's height: the whole block when it has at most `maxRows` rows under its header, else cut at
    /// the bottom of the `maxRows`-th row under the header.
    ///
    /// The reducer's rule reads the header, the `maxRows` rows under it and whether one more row follows, so the rows
    /// after that one are not sent: the call is the same for a group of 5 and for one of 1,000 (it sent a pair of
    /// numbers a member, made into JSON in the lift's turn).
    ///
    /// - Parameters:
    ///   - rows: The lifted rows' y ranges, top to bottom (the header first); empty rows do not count.
    ///   - top: The card's top.
    ///   - full: The card's uncut height.
    static func cardHeight(rows: some Sequence<ClosedRange<CGFloat>>, top: CGFloat, full: CGFloat, maxRows: Int = 3) -> CGFloat {
        let limit = max(0, maxRows)
        var sent: [[Double]] = [], shown = 0
        for row in rows {
            sent.append([Double(row.lowerBound), Double(row.upperBound)])
            if row.upperBound > row.lowerBound { shown += 1 }
            if shown > limit + 1 { break } // one row past the cut: the block is taller than its card
        }
        let request = Wire.CardHeight(rows: sent, top: Double(top), full: Double(full), max_rows: limit)
        return call(request, as: Wire.HeightReply.self).map { CGFloat($0.height) } ?? full
    }

    /// The top-level blocks of `rows` (a laid-out list), top to bottom.
    ///
    /// A block opens at a top-level row and takes the rows that belong to it. A group's block holds its header,
    /// its members, its "Done" and "Show more" rows and every subgroup under it (rows deeper than the top level),
    /// so a parent and its subgroups are one block. A loose workspace's block is its row.
    static func blocks(of rows: [SidebarRow]) -> [Block] {
        blocks(of: rows[...], from: 0)
    }

    /// ``blocks(of:)`` for a run of a list's rows that starts at row `start` of the list: each block's `row` is its
    /// first row's place in the list. The run's blocks are the list's when it starts where a block starts (a block's
    /// first row leaves nothing of the rows above it to read) and ends where one ends.
    static func blocks(of rows: ArraySlice<SidebarRow>, from start: Int) -> [Block] {
        // A group's one row starts its group's block, as its header did (`SidebarLayout+SoleMember`).
        let heads = rows.map { $0.standingHeader ?? $0 }
        guard let answer = call(Wire.Blocks(rows: heads.map(Wire.Row.init)), as: Wire.BlocksReply.self) else { return [] }
        return answer.blocks.compactMap { block in
            guard heads.indices.contains(block.head) else { return nil }
            return Block(range: CGFloat(block.low)...CGFloat(max(block.low, block.high)), head: heads[block.head],
                         nextIndex: block.next_index, row: start + block.head)
        }
    }

    /// Whether `row` (a group's one row as its header, ``blocks(of:)``) starts a block whatever rows are above it: a
    /// top-level row that is not a group's member. Some rows that start a block are not known by this alone (a row
    /// of another kind inside a group): a false answer only says the rows above must be read to tell.
    static func startsBlock(_ row: SidebarRow) -> Bool {
        guard row.height > 0, row.depth == 0 else { return false }
        switch row.key {
        case .workspace, .item, .doneFold, .showMore: return row.group == nil
        default: return true
        }
    }

    /// This plan as the reducer reads it.
    private var wire: Wire.Plan {
        Wire.Plan(blocks: Wire.blocks(blocks), group_top: Double(groupTop), card: Double(card), lead: Double(lead),
                  trail: Double(trail), allowed: allowed, origin: origin)
    }

    private static func call<Request: Encodable, Response: Decodable>(_ request: Request, as: Response.Type) -> Response? {
        RustSidebarClient.call("sidebar_group_drag", request, as: Response.self)
    }

    /// The `sidebar_group_drag` op's JSON (cmux-layout-reducer `sidebar_group_drag.rs`).
    private enum Wire {
        /// A row's kind as block grouping reads it; any other row opens its own block. A block of a band's items is
        /// named, since it is no node of its band: the node under it is the one it stands before (`next_index`).
        static func kind(_ key: SidebarRowKey) -> String {
            switch key {
            case .section: "section"
            case .emptySection: "empty_section"
            case .group: "group"
            case .workspace: "workspace"
            case .item: "item"
            case .doneFold: "done_fold"
            case .showMore: "show_more"
            case .block: "block"
            default: "other"
            }
        }

        struct Row: Encodable {
            var kind: String
            var group: String?
            var group_id: String?
            var depth: Int
            var y: Double
            var height: Double
            var sibling_index: Int
            init(_ row: SidebarRow) {
                kind = Wire.kind(row.key)
                group = row.group?.rawValue
                group_id = if case let .group(id) = row.key { id.rawValue } else { nil }
                (depth, y, height, sibling_index) = (row.depth, Double(row.y), Double(row.height), row.siblingIndex)
            }
        }

        struct Block: Codable {
            var low: Double
            var high: Double
            var head: Int
            var head_kind: String
            var head_sibling_index: Int
            var next_index: Int
        }

        /// Swift's blocks sent back; `head` is the block's own index, so an answer's head names a block.
        static func blocks(_ blocks: [SidebarGroupDragPlan.Block]) -> [Block] {
            blocks.enumerated().map { index, block in
                Block(low: Double(block.range.lowerBound), high: Double(block.range.upperBound), head: index,
                      head_kind: kind(block.head.key), head_sibling_index: block.head.siblingIndex,
                      next_index: block.nextIndex)
            }
        }

        struct Plan: Codable {
            var blocks: [Block]
            var group_top: Double
            var card: Double
            var lead: Double
            var trail: Double
            var allowed: [Bool]?
            var origin: Int
        }

        struct Blocks: Encodable { let op = "blocks"; var rows: [Row] }
        struct Make: Encodable {
            let op = "make"
            var blocks: [Block]
            var group_top: Double
            var card: Double
            var lead: Double
            var trail: Double
            var allowed: [Bool]?
        }
        struct Slot: Encodable { let op = "slot"; var plan: Plan; var centre: Double }
        struct Top: Encodable { let op = "top"; var plan: Plan; var slot: Int }
        struct CardHeight: Encodable {
            let op = "card_height"
            var rows: [[Double]]
            var top: Double
            var full: Double
            var max_rows: Int
        }
        struct Drop: Encodable { let op = "external_drop_blocks"; var blocks: [Block]; var y: Double }

        struct BlocksReply: Decodable { var blocks: [Block] }
        struct PlanReply: Decodable { var plan: Plan }
        struct SlotReply: Decodable { var slot: Int }
        struct TopReply: Decodable { var top: Double }
        struct HeightReply: Decodable { var height: Double }
        struct DropAnswer: Decodable { var head: Int; var index: Int }
        struct DropReply: Decodable { var drop: DropAnswer? }
    }
}
