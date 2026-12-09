import CoreGraphics

// SIDEBAR GROUP DRAG WINDOW: a group's lift cut the whole base into blocks, asked the document for the drop beside
// every one of them and then sent the reducer the whole plan (every block, every slot's answer) at each pointer move
// and each slot change. All of it grew with the list, the drops with its square (Aziz 2026-12-07, about 1,400
// workspaces: "it took a few seconds after the start of the drag gesture to get moving"). A card stands in one place:
// its slot is read from the blocks next to it and the nearest slot that takes the drop. This type keeps the base and
// cuts blocks, asks for drops and keeps answers only where the card has been. The rules stay the reducer's
// (`sidebar_group_drag`: `blocks`, `make`, `slot`, `top`); it is sent a run of the list chosen so that its answer is
// the whole list's (`SidebarGroupDragSlotsTests` compares the two over random lists).

/// A held group drag's slots over its base (`SidebarGroupDragPlan`), worked out where the card is.
///
/// A slot is named by the base row its block below starts at (`base.rows.count`: the slot past the last block), so
/// a slot keeps its name however much of the list has been cut into blocks.
@MainActor final class SidebarGroupDragSlots {
    typealias Block = SidebarGroupDragPlan.Block

    /// The list without the dragged group, as it was at lift: the shown layout with the group's rows taken out, or
    /// laid out once where that cannot be done (`SidebarLayout.lifting`).
    let base: SidebarLayout
    /// Where the group's top was at lift (base coordinates).
    let groupTop: CGFloat
    /// The lifted card's height (capped).
    let card: CGFloat
    /// The spacing the list keeps between the block before the card and the card (the slot past the last block).
    let lead: CGFloat
    /// The spacing the list keeps between the card and the block after it.
    let trail: CGFloat
    /// The dragged rows (hidden under the card), y from the card's top.
    let carried: [SidebarRow]
    /// The slot the group came from: a drop there moves nothing.
    private(set) var origin = 0

    /// The drop right after (`true`) or before a block, nil where none is accepted.
    private let beside: (Block, Bool) -> SidebarGroupDrag.Drop?
    /// The run of the base's rows that is cut into blocks: it starts where a block starts and ends where one ends.
    private var rows = 0..<0
    /// The run's blocks, top to bottom.
    private var blocks: [Block] = []
    /// Per slot asked about: the drop there, nil where none is accepted.
    private var drops: [Int: SidebarGroupDrag.Drop?] = [:]
    /// Per Pinned ↔ Unpinned seam slot: `(seamY, pinnedSideDrop, unpinnedSideDrop)` so crossing the hairline
    /// divider between Pinned and the unpinned list smoothly selects either end-of-Pinned or index-0-of-Unpinned.
    private var seamDrops: [Int: (seamY: CGFloat, pinned: SidebarGroupDrag.Drop?, unpinned: SidebarGroupDrag.Drop?)] = [:]
    /// Per slot the card stood in: the card's top there.
    private var tops: [Int: CGFloat] = [:]
    /// Per slot under the card's centre: the slot the card takes (the nearest one that takes the drop).
    private var taken: [Int: Int] = [:]

    /// How many block starts a run grows by at a time.
    private static let step = 16
    /// A card this far from the run starts a new run there (a rebase, a jump) rather than growing the run to it.
    private static let far: CGFloat = 4000

    /// How far the open gap pushes the blocks at and below the slot.
    var gap: CGFloat { card + trail }

    /// Slots over `base` for a card `card` tall whose top was at `groupTop` (`SidebarGroupDragPlan.init`).
    ///
    /// - Parameter beside: The drop right after (`true`) or before a block of the base, nil where none is accepted;
    ///   asked once per block side the card comes near.
    init(base: SidebarLayout, groupTop: CGFloat, card: CGFloat, lead: CGFloat, trail: CGFloat, carried: [SidebarRow],
         beside: @escaping (Block, Bool) -> SidebarGroupDrag.Drop?) {
        self.base = base
        self.groupTop = groupTop
        self.card = card
        self.lead = lead
        self.trail = trail
        self.carried = carried
        self.beside = beside
        // The reducer's origin (`make`): the number of blocks whose middle is above the group's top.
        let at = under(groupTop) { SidebarGroupDragPlan(blocks: $0, groupTop: groupTop, card: card, lead: lead, trail: trail).origin }
        origin = settle(at)
    }

    /// The slot a card whose centre is at `centre` (list coordinates) takes (`SidebarGroupDragPlan.slot`).
    func slot(cardCentre centre: CGFloat) -> Int {
        let at = under(centre - card / 2) { self.plan($0).slot(cardCentre: centre) }
        let name = slotName(at)
        if let known = taken[name] { return known }
        let taken = nearest(to: at, centre: centre)
        self.taken[name] = taken
        return taken
    }

    /// The top of the card standing in `slot` (`SidebarGroupDragPlan.top`); the group's own for a slot never taken.
    func top(of slot: Int) -> CGFloat {
        tops[slot] ?? groupTop
    }

    /// The drop the card makes in `slot`, nil where none is accepted (and for a slot never taken).
    func drop(at slot: Int) -> SidebarGroupDrag.Drop? {
        drops[slot] ?? nil
    }

    /// The drop the card makes in `slot` when its centre is at `cardCentre`. On the Pinned ↔ Unpinned seam slot,
    /// a card whose top is above the hairline divider lands at the end of Pinned; at or below it lands at index 0
    /// of the unpinned list.
    func drop(at slot: Int, cardCentre: CGFloat) -> SidebarGroupDrag.Drop? {
        if let seam = seamDrops[slot] {
            let top = cardCentre - card / 2
            return top < seam.seamY ? (seam.pinned ?? seam.unpinned) : (seam.unpinned ?? seam.pinned)
        }
        return drops[slot] ?? nil
    }

    /// The list as drawn with the card in `slot` (`SidebarGroupDragPlan.layout`).
    func layout(slot: Int) -> SidebarLayout {
        SidebarGroupDragPlan.layout(base, top: top(of: slot), card: card, gap: gap, carried: carried)
    }

    // MARK: - The slot under a point

    /// A plan over `blocks` that takes every slot: its slot for a centre is the count of its blocks above the card.
    private func plan(_ blocks: [Block], allowed: [Bool]? = nil) -> SidebarGroupDragPlan {
        SidebarGroupDragPlan(window: blocks, groupTop: groupTop, card: card, lead: lead, trail: trail, allowed: allowed)
    }

    /// The run's slot under base y `y`: how many of the list's blocks have their middle above it, as `count` reads it
    /// from a few blocks (the reducer's `raw_slot`). The blocks' middles rise down the list, so a count strictly
    /// inside the blocks asked about, or at an end that is the list's own, is the whole list's.
    private func under(_ y: CGFloat, count: ([Block]) -> Int) -> Int {
        cover(y)
        let at = lastBlock(startingAtOrAbove: y)
        var low = max(0, at - 2), high = min(blocks.count, at + 3)
        // wakeup-allow: ends within the list: each round widens low..<high by a block or grows the run by at least a row toward an end of the list, and at the list's two ends both sides are known
        while true {
            let found = count(Array(blocks[low..<high]))
            let aboveKnown = found > 0 || (low == 0 && rows.lowerBound == 0)
            let belowKnown = found < high - low || (high == blocks.count && rows.upperBound == base.rows.count)
            if aboveKnown, belowKnown { return low + found }
            if !aboveKnown {
                if low == 0 {
                    let added = growUp()
                    high += added
                    low = max(0, added - 4)
                } else {
                    low = max(0, low - 4)
                }
            }
            if !belowKnown {
                if high == blocks.count { growDown() }
                high = min(blocks.count, high + 4)
            }
        }
    }

    /// The last block of the run that starts at or above `y`; -1 when none does.
    private func lastBlock(startingAtOrAbove y: CGFloat) -> Int {
        var (low, high) = (0, blocks.count)
        while low < high {
            let middle = (low + high) / 2
            if blocks[middle].range.lowerBound <= y { low = middle + 1 } else { high = middle }
        }
        return low - 1
    }

    /// The name of the run's slot `at`: the base row its block below starts at.
    private func slotName(_ at: Int) -> Int {
        at < blocks.count ? blocks[at].row : rows.upperBound
    }

    // MARK: - The slot the card takes

    /// The slot the card takes when its centre is over the run's slot `raw`: `raw` if it takes the drop, else the
    /// nearest slot that does (the reducer's `slot`, asked with the slots out to the first one that takes it).
    private func nearest(to raw: Int, centre: CGFloat) -> Int {
        var raw = raw
        var reach = 0
        // wakeup-allow: ends within the list: the reach rises by one a round and the run grows to hold it, until a slot takes the drop or the reach covers every block of the list
        while true {
            raw += grow(toHold: raw - reach - 1, raw + reach)
            let up = raw - reach, down = raw + reach
            if (up >= 0 && takes(up)) || (down <= blocks.count && takes(down)) { break }
            // No slot of the list takes the drop (the origin always does): the card stays where it came from.
            if up <= 0, down >= blocks.count { return origin }
            reach += 1
        }
        let low = max(0, raw - reach), high = min(blocks.count, raw + reach)
        let found = plan(Array(blocks[low..<high]), allowed: (low...high).map { takes($0) }).slot(cardCentre: centre)
        return settle(low + min(max(found, 0), high - low))
    }

    /// Whether the run's slot `at` takes the drop: the origin always does.
    private func takes(_ at: Int) -> Bool {
        slotName(at) == origin || drop(inRun: at) != nil
    }

    private static func isPinnedSection(_ section: SectionID) -> Bool {
        switch section {
        case .pinned, .custom(SidebarDocStore.pinnedSection): true
        case .machine, .custom: false
        }
    }

    /// The drop in the run's slot `at`: after the block above it, else before the block below it. On the seam
    /// between a Pinned block and an Unpinned block, records both sides (`seamDrops`) so `drop(at:cardCentre:)`
    /// reaches both end-of-Pinned and index-0-of-Unpinned across the divider.
    private func drop(inRun at: Int) -> SidebarGroupDrag.Drop? {
        let name = slotName(at)
        if let known = drops[name] { return known }
        let above = at > 0 ? beside(blocks[at - 1], true) : nil
        let below = at < blocks.count ? beside(blocks[at], false) : nil
        if at > 0, at < blocks.count,
           Self.isPinnedSection(blocks[at - 1].head.section),
           !Self.isPinnedSection(blocks[at].head.section) {
            let seamY = (blocks[at - 1].range.upperBound + blocks[at].range.lowerBound) / 2
            seamDrops[name] = (seamY, above, below)
        }
        let made = above ?? below
        drops[name] = .some(made)
        return made
    }

    /// The name of the run's slot `at`, with its drop and the card's top there kept for the drag.
    private func settle(_ at: Int) -> Int {
        let at = at + grow(toHold: at - 1, at)
        let name = slotName(at)
        _ = drop(inRun: at)
        if tops[name] == nil {
            // The reducer's `top`: the block's top, or past the list's last block, or the group's own in an empty list.
            tops[name] = if at < blocks.count { plan([blocks[at]]).top(of: 0) } else { plan(Array(blocks.suffix(1))).top(of: blocks.isEmpty ? 0 : 1) }
        }
        return name
    }

    // MARK: - The run

    /// Makes the run hold the block under `y` and two more either side of it (fewer at the list's ends).
    private func cover(_ y: CGFloat) {
        if let first = blocks.first, let last = blocks.last {
            if y < first.range.lowerBound - Self.far || y > last.range.upperBound + Self.far { start(at: y) }
        } else {
            start(at: y)
        }
        // wakeup-allow: ends within the list: each round adds at least a row above or below the run, or returns
        while true {
            let at = lastBlock(startingAtOrAbove: y)
            if at < 2, rows.lowerBound > 0 {
                growUp()
            } else if at > blocks.count - 3, rows.upperBound < base.rows.count {
                growDown()
            } else {
                return
            }
        }
    }

    /// Grows the run until it holds its blocks `low` through `high` (or reaches the list's ends). Returns how far
    /// the run's blocks moved down in it: the blocks added above.
    private func grow(toHold low: Int, _ high: Int) -> Int {
        var added = 0
        while low + added < 0, rows.lowerBound > 0 { added += growUp() }
        while high + added >= blocks.count, rows.upperBound < base.rows.count { growDown() }
        return added
    }

    /// A new run around base y `y`: the rows from the block start at or above it to the next one.
    private func start(at y: CGFloat) {
        guard !base.rows.isEmpty else { return (rows, blocks) = (0..<0, []) }
        let row = base.lastIndex(startingAtOrBefore: y) ?? 0
        rows = blockStart(atOrAbove: row, passing: 1)..<blockStart(below: row, passing: 1)
        blocks = SidebarGroupDragPlan.blocks(of: base.rows[rows], from: rows.lowerBound)
    }

    /// Adds the rows above the run, back to the `step`-th block start. Returns the blocks added.
    @discardableResult private func growUp() -> Int {
        guard rows.lowerBound > 0 else { return 0 }
        let low = blockStart(atOrAbove: rows.lowerBound - 1, passing: Self.step)
        let added = SidebarGroupDragPlan.blocks(of: base.rows[low..<rows.lowerBound], from: low)
        rows = low..<rows.upperBound
        blocks.insert(contentsOf: added, at: 0)
        return added.count
    }

    /// Adds the rows below the run, through to the `step`-th block start.
    private func growDown() {
        guard rows.upperBound < base.rows.count else { return }
        let high = blockStart(below: rows.upperBound, passing: Self.step)
        blocks += SidebarGroupDragPlan.blocks(of: base.rows[rows.upperBound..<high], from: rows.upperBound)
        rows = rows.lowerBound..<high
    }

    /// The `count`-th row at or above `row` that starts a block whatever is above it; the list's first row when
    /// there are fewer.
    private func blockStart(atOrAbove row: Int, passing count: Int) -> Int {
        var (at, left) = (row, count)
        while at > 0 {
            if startsBlock(at) {
                left -= 1
                if left == 0 { return at }
            }
            at -= 1
        }
        return 0
    }

    /// The `count`-th row below `row` that starts a block whatever is above it; the list's end when there are fewer.
    private func blockStart(below row: Int, passing count: Int) -> Int {
        var (at, left) = (row + 1, count)
        while at < base.rows.count {
            if startsBlock(at) {
                left -= 1
                if left == 0 { return at }
            }
            at += 1
        }
        return base.rows.count
    }

    private func startsBlock(_ row: Int) -> Bool {
        SidebarGroupDragPlan.startsBlock(base.rows[row].standingHeader ?? base.rows[row])
    }
}
