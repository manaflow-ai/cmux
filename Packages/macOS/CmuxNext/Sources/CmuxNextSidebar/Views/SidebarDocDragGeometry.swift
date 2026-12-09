import CoreGraphics
import Foundation

// SIDEBAR DRAG WINDOW: a document drag asked the reducer every question (`SidebarDragGeometry.hit`, `edgeY`,
// `beside`) with one slot for every row of the list and the whole acceptance table, as JSON, and the reducer built
// its geometry over all of them to answer about one place. A pointer move asked three or four such questions, and a
// group's lift asked one or two for every top-level block of the list, so the lift's cost grew with the square of
// the rows (Aziz 2026-12-07, about 1,400 workspaces: "it took a few seconds after the start of the drag gesture to
// get moving"). The rules read little of the list for one answer: the line under the point and the one after it, the
// headers of the groups those rows sit in, and where each of those groups ends. This type keeps the drag's base
// layout, makes a row's slot only when a question reaches it, and sends the reducer that window. The rules stay in
// Rust (`sidebar_drag_geometry.rs`); what is sent is chosen so the answer is the whole list's
// (`SidebarDocDragGeometryWindowTests` compares the two over random lists).

/// A document drag's hit geometry over the drag's base layout (the list as drawn without the dragged rows and the
/// gap): one slot per workspace, group, listed item and section row and per block item; folder rows take no drop.
@MainActor final class SidebarDocDragGeometry {
    /// One slot and the list row it draws.
    struct Entry {
        var slot: SidebarDragGeometry.Slot
        /// Nil for a block's item (a tile, a chip, a pinned row): the block draws it, not a list row.
        var row: SidebarRow?
    }

    /// The drag's base layout.
    let layout: SidebarLayout
    /// The outliner rule's indent (`SidebarDragGeometry.outline`).
    var outline: (indent: SidebarIndent, leading: CGFloat, width: CGFloat)? {
        didSet { window = nil }
    }
    /// The drop that leaves the dragged rows where they are (`SidebarDragGeometry.home`). A geometry made again
    /// under a held drag (the rows changed) starts without it: the place it named may be gone. The list names it
    /// again when it is still the rows' own place (`SidebarListView.keepHome`).
    var home: SidebarDocTarget? {
        didSet { window = nil }
    }

    private let doc: SidebarDocDrag
    private let width: CGFloat
    private let acceptance: [String: SidebarDocAcceptance]
    private let blocks: [String: SidebarRegionLayout]
    /// Each row's slots, made when a question first reaches the row.
    private var made: [Int: [Entry]] = [:]
    /// For a row whose slot sits in a group: the row that draws that group's header slot (none when the list draws no
    /// such header).
    private var parents: [Int: Int] = [:]
    /// For a header's row: the last row under it whose slot is in its group, and the first one that is its member.
    private var ends: [Int: (last: Int?, first: Int?)] = [:]
    /// For a header's row: member rows whose per-side acceptance has `before != after` (pinned prefix and/or
    /// archived suffix boundaries), cached once per header so windowed geometry matches full geometry on large groups.
    private var boundaries: [Int: [Int]] = [:]
    /// Top-level boundary rows per section (`topLevelBoundaryRows(in:)`), cached once per section per drag.
    private var sectionBoundaries: [String: [Int]] = [:]
    /// The window the last question was answered from; the next one near it is answered from it too.
    private var window: Window?

    /// A table key no slot has: it keeps a window's table from reading as "no table" when none of its slots is in it.
    private static let noSlot = "<no slot>"
    /// How far past a question's rows a new window reaches, so the pointer's next moves are answered from it.
    private static let reach: CGFloat = 240

    init(_ doc: SidebarDocDrag, layout: SidebarLayout, width: CGFloat, acceptance: [String: SidebarDocAcceptance],
         blocks: [String: SidebarRegionLayout]) {
        self.doc = doc
        self.layout = layout
        self.width = width
        self.acceptance = acceptance
        self.blocks = blocks
    }

    /// The slot under `point` (or the nearest one above or below the slots), its zone and the move a drop there makes
    /// (`SidebarDragGeometry.hit`).
    func hit(_ point: CGPoint) -> SidebarDragGeometry.Hit? {
        window(from: point.y, to: point.y).geometry.hit(point)
    }

    /// The base y a dragged list card's drop is hit-tested at (`SidebarDragGeometry.edgeY`).
    func edgeY(top: CGFloat, bottom: CGFloat, x: CGFloat, movingUp: Bool, gapY: CGFloat?, gapHeight: CGFloat,
               current: SidebarDocTarget?, reversing: Bool) -> CGFloat? {
        // The rule hit-tests the card's leading edge in the base and one turning-back margin either side of it.
        let edges = [top, bottom].map { SidebarDragGeometry.baseY(displayY: $0, gapY: gapY, gapHeight: gapHeight) }
        let margin = SidebarDragGeometry.maxHysteresis
        return window(from: min(edges[0], edges[1]) - margin, to: max(edges[0], edges[1]) + margin).geometry
            .edgeY(top: top, bottom: bottom, x: x, movingUp: movingUp, gapY: gapY, gapHeight: gapHeight, current: current,
                   reversing: reversing)
    }

    /// A drop right before or after row `index`'s slot keyed `key` (a section's slot: first in it), if accepted there
    /// (`SidebarDragGeometry.beside`). The rule reads that slot and its table entry alone.
    func beside(row index: Int, key: String, after: Bool) -> SidebarDragGeometry.Hit? {
        guard layout.rows.indices.contains(index), let entry = entries(at: index).first(where: { $0.slot.key == key }) else { return nil }
        return SidebarDragGeometry(slots: [entry.slot], acceptance: table(for: [entry])).beside(key, after: after)
    }

    /// The list row `slot` (a hit's) draws; nil for a block's item.
    func row(for slot: SidebarDragGeometry.Slot) -> SidebarRow? {
        guard let entries = window?.entries else { return nil }
        return (entries.last { $0.slot == slot } ?? entries.last { $0.slot.key == slot.key })?.row
    }

    /// Every slot of the list, top to bottom, with the row it draws: what the reducer was sent before the window.
    func all() -> [Entry] {
        layout.rows.indices.flatMap { entries(at: $0) }
    }

    // MARK: - The window

    private struct Window {
        /// The rows whose every slot the window holds.
        var rows: Range<Int>
        var entries: [Entry]
        var geometry: SidebarDragGeometry
    }

    /// A window that answers a hit anywhere from `top` to `bottom` (base y) as the whole list would.
    private func window(from top: CGFloat, to bottom: CGFloat) -> Window {
        let needed = span(from: top, to: bottom)
        if let window, window.rows.lowerBound <= needed.lowerBound, window.rows.upperBound >= needed.upperBound { return window }
        let made = makeWindow(span(from: top - Self.reach, to: bottom + Self.reach))
        window = made
        return made
    }

    /// The rows a hit between `top` and `bottom` can land on, with the rows next to them that the rules read.
    ///
    /// The line under a point is the last one that starts at or above it (the first line for a point above them
    /// all): so from the third row with a slot at or above `top` (a block's first line may start under its row's
    /// top) through the second one under `bottom` (an open header's bottom edge drops before the row under it).
    private func span(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        let count = layout.rows.count
        guard count > 0 else { return 0..<0 }
        var low = layout.lastIndex(startingAtOrBefore: top) ?? 0
        var found = entries(at: low).isEmpty ? 0 : 1
        while low > 0, found < 3 {
            low -= 1
            if !entries(at: low).isEmpty { found += 1 }
        }
        var high = max(low, layout.lastIndex(startingAtOrBefore: bottom) ?? 0)
        found = 0
        while high < count - 1, found < 2 {
            high += 1
            if !entries(at: high).isEmpty { found += 1 }
        }
        return low..<(high + 1)
    }

    /// The window over `rows`: their slots, and from the rest of the list the slots the rules read for a hit on one
    /// of them. For each group one of the rows is or sits in (at any depth): its header's slot, which carries its
    /// place in the tree and its table entry, and the last slot under it, which ends its block (`around` picks before
    /// or after the group by the block's middle, the outliner rule asks whether a row is a block's last). For an open
    /// header among the rows: its first member (its bottom edge drops before that member).
    private func makeWindow(_ rows: Range<Int>) -> Window {
        var extra = Set<Int>()
        var groups = Set<Int>()
        for index in rows {
            let own = entries(at: index)
            guard !own.isEmpty else { continue }
            if own.contains(where: { $0.slot.kind == .group }) { groups.insert(index) }
            groups.formUnion(headers(above: index))
            // A clamped top-level row snaps to its section's boundary (archived suffix), which may be off the window.
            for entry in own where entry.slot.parent == nil && isClamped(entry.slot) {
                extra.formUnion(topLevelBoundaryRows(in: entry.slot.section))
            }
        }
        for header in groups {
            extra.insert(header)
            let end = ends(of: header)
            if let last = end.last {
                extra.insert(last)
                // The headers between that slot and this group: the slot reaches the group through them.
                for between in headers(above: last) {
                    if between == header { break }
                    extra.insert(between)
                }
            }
            if rows.contains(header), let first = end.first { extra.insert(first) }
            extra.formUnion(boundaryRows(of: header))
        }
        let indices = extra.subtracting(rows).union(rows).sorted()
        let entries = indices.flatMap { self.entries(at: $0) }
        var geometry = SidebarDragGeometry(slots: entries.map(\.slot), acceptance: table(for: entries))
        geometry.outline = outline
        geometry.home = home
        return Window(rows: rows, entries: entries, geometry: geometry)
    }

    /// Direct member rows of `header` whose per-side acceptance has `before != after` (pinned prefix
    /// and/or archived suffix boundary), cached once per group per drag.
    private func boundaryRows(of header: Int) -> [Int] {
        if let cached = boundaries[header] { return cached }
        guard !acceptance.isEmpty, let groupID = entries(at: header).first?.slot.key else {
            boundaries[header] = []
            return []
        }
        let end = ends(of: header)
        guard let last = end.last, last > header else {
            boundaries[header] = []
            return []
        }
        var found: [Int] = []
        for index in (header + 1)...last {
            guard let slot = entries(at: index).first?.slot, slot.parent == groupID else { continue }
            let acc = acceptance[slot.key] ?? slot.item.flatMap { acceptance[$0] }
            if let acc, acc.before != acc.after {
                found.append(index)
                if found.count == 2 { break }
            }
        }
        boundaries[header] = found
        return found
    }

    private func isClamped(_ slot: SidebarDragGeometry.Slot) -> Bool {
        (acceptance[slot.key] ?? slot.item.flatMap { acceptance[$0] })?.clamped == true
    }

    /// Top-level rows of `section` whose per-side acceptance has `before != after` (the archived suffix
    /// boundary), cached once per section per drag, so a clamped top-level hit snaps as the full geometry does.
    private func topLevelBoundaryRows(in section: String) -> [Int] {
        if let cached = sectionBoundaries[section] { return cached }
        var found: [Int] = []
        for index in layout.rows.indices {
            // Read the table by the row's item first: only a one-sided row is made into slots.
            let row = layout.rows[index]
            guard row.depth == 0, row.group == nil, let id = doc.item(row.key),
                  let acc = acceptance[id], acc.before != acc.after,
                  let slot = entries(at: index).first?.slot, slot.section == section, slot.parent == nil,
                  slot.kind == .row || slot.kind == .group else { continue }
            found.append(index)
            if found.count == 2 { break }
        }
        sectionBoundaries[section] = found
        return found
    }

    /// The acceptance table's entries for `entries`' slots (the reducer looks a slot up by its key, then by its item).
    /// A table with entries never goes empty: an empty table accepts every place.
    private func table(for entries: [Entry]) -> [String: SidebarDocAcceptance] {
        guard !acceptance.isEmpty else { return [:] }
        var table: [String: SidebarDocAcceptance] = [:]
        for entry in entries {
            if let accepted = acceptance[entry.slot.key] { table[entry.slot.key] = accepted }
            if let item = entry.slot.item, let accepted = acceptance[item] { table[item] = accepted }
        }
        if table.isEmpty { table[Self.noSlot] = SidebarDocAcceptance(before: false, into: false, after: false) }
        return table
    }

    // MARK: - A row's slots

    /// The rows that draw the headers of the groups row `index`'s slot sits in, nearest first.
    private func headers(above index: Int) -> [Int] {
        var chain: [Int] = []
        var current = index
        while let parent = parent(of: current), !chain.contains(parent) {
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// The row that draws the header slot row `index`'s slot names as its group.
    private func parent(of index: Int) -> Int? {
        _ = entries(at: index)
        return parents[index]
    }

    /// Row `index`'s slots (none for a row that takes no drop), made once.
    func entries(at index: Int) -> [Entry] {
        if let made = made[index] { return made }
        let entries = makeEntries(at: index)
        made[index] = entries
        return entries
    }

    private func makeEntries(at index: Int) -> [Entry] {
        var row = layout.rows[index]
        guard let section = doc.section(row.section) else { return [] }
        // A group's one row is its group's slot, as its header was: a drop goes before, into or after the group.
        if let header = row.standingHeader { row = header }
        let frame = CGRect(x: 0, y: row.y, width: width, height: row.height)
        switch row.key {
        case .workspace, .group, .item:
            guard let id = doc.item(row.key) else { return [] }
            var parent: String?
            var kind = SidebarDragGeometry.Slot.Kind.row
            if case .group = row.key {
                kind = .group
                // A subgroup's slot names the group whose header is open one level up.
                if row.depth > 0, let (group, at) = header(above: index, depth: row.depth - 1) {
                    parent = doc.item(.group(group))
                    parents[index] = at
                }
            } else if let group = row.group {
                parent = doc.item(.group(group))
                if let at = headerRow(of: group, named: parent) { parents[index] = at }
            }
            return [Entry(slot: .init(key: id, item: id, section: section, parent: parent, frame: frame, kind: kind,
                                      collapsed: kind == .group && row.isCollapsed), row: row)]
        case .section, .emptySection:
            return [Entry(slot: .init(key: section, item: nil, section: section, frame: frame, kind: .section), row: row)]
        case let .emptyGroup(group):
            // Its own key, the group as item and parent: a drop goes into the group, by the group's acceptance.
            guard let id = doc.item(.group(group)) else { return [] }
            if let at = headerRow(of: group, named: id) { parents[index] = at }
            return [Entry(slot: .init(key: "empty:" + id, item: id, section: section, parent: id, frame: frame, kind: .emptyGroup), row: row)]
        case let .block(id):
            // A block's items: tiles and rows of its own arrangement, at their base frames.
            return blocks[id].map { doc.blockSlots($0, at: row.y).map { Entry(slot: $0, row: nil) } } ?? []
        case .folder, .status, .listHeader, .doneFold, .showMore:
            return []
        }
    }

    /// The group whose header is open at `depth` above row `index`, with its row: the nearest header above at
    /// `depth` or shallower, when it is at `depth` (a shallower one closed it). Only a header with a slot counts.
    private func header(above index: Int, depth: Int) -> (GroupID, Int)? {
        var at = index - 1
        while at >= 0 {
            let raw = layout.rows[at]
            let row = raw.standingHeader ?? raw
            if case let .group(group) = row.key, row.depth <= depth, doc.section(raw.section) != nil, doc.item(row.key) != nil {
                return row.depth == depth ? (group, at) : nil
            }
            at -= 1
        }
        return nil
    }

    /// The row whose slot is group `group`'s header, keyed `key`.
    private func headerRow(of group: GroupID, named key: String?) -> Int? {
        guard let key, let at = layout.position(of: .group(group)),
              entries(at: at).contains(where: { $0.slot.kind == .group && $0.slot.key == key }) else { return nil }
        return at
    }

    /// Under the header at row `header`: the last row whose slot is in its group (at any depth), and the first whose
    /// slot is its member. The rows under a header are the ones deeper than it, as a lift takes them.
    private func ends(of header: Int) -> (last: Int?, first: Int?) {
        if let known = ends[header] { return known }
        let depth = depth(at: header)
        var end = header + 1
        while end < layout.rows.count, self.depth(at: end) > depth { end += 1 }
        var last: Int?
        var at = end - 1
        while at > header, last == nil {
            if !entries(at: at).isEmpty, headers(above: at).contains(header) { last = at }
            at -= 1
        }
        var first: Int?
        at = header + 1
        while at < end, first == nil {
            if parent(of: at) == header, entries(at: at).contains(where: { $0.slot.kind == .row || $0.slot.kind == .group }) { first = at }
            at += 1
        }
        ends[header] = (last, first)
        return (last, first)
    }

    /// The level row `index` draws at as its slot reads it (a group's one row: its header's).
    private func depth(at index: Int) -> Int {
        let row = layout.rows[index]
        return row.standsForGroup && row.group != nil ? row.depth - 1 : row.depth
    }
}
