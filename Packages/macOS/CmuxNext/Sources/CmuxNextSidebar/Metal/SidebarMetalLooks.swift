import AppKit
import CmuxMetalListCore

/// Each drawn workspace row's and group header's drawing, kept by everything the drawing reads (`look`): a row drawn
/// again as it was before (the hover left it, a status went back, a drop mark cleared) replays what it drew then
/// (`ListDisplayBuilder.replay`) instead of configuring, laying out, displaying and compiling a row view again.
///
/// In a fling with the pointer over the list, every row the hover crosses is laid out twice, as the hover comes and as it
/// goes: about 3.5 row layouts a frame for n5000 on cmux19 (Metal CPU p95 9.0 ms, today's views 6.9), each mostly AppKit
/// layout and display of the template (`settle`). The second of those is a replay.
@MainActor final class SidebarMetalLooks {
    /// Recordings are a row's primitives (a few kilobytes): enough for every held row in a few looks each.
    static let limits = ListLRUCache<Int, ListDisplayRecording>.Limits(bytes: 16 << 20, count: 2_048)
    private let cache = ListLRUCache<Int, ListDisplayRecording>(limits: limits)
    /// Rows drawn from a recording, and rows recorded (the bench's counters).
    private(set) var replayed = 0, recorded = 0

    var count: Int { cache.count }
    var bytes: Int { cache.totalCost }

    func recording(for look: Int) -> ListDisplayRecording? {
        guard let recording = cache.value(for: look) else { return nil }
        replayed += 1
        return recording
    }

    func keep(_ recording: ListDisplayRecording, for look: Int) {
        cache.insert(recording, for: look, cost: recording.cost)
        recorded += 1
    }

    /// Something every row reads changed (the look, the theme, a lost picture, the list-wide inputs): no recording holds.
    func removeAll() { cache.removeAll() }
}

extension SidebarMetalList {
    /// Everything `row`'s drawing reads now: the Metal row (its frame, slot and line slices), what the row shows of the
    /// model (`inputs(of:in:)`) and of the whole list (`drawnListInputs`), the states `configure` gives its view, its
    /// marks, and the drawing context. Nil for a row that has no inputs of its own (it is never replayed).
    func look(of metal: SidebarMetalRow, row: SidebarRow, in list: SidebarListView, context: ListLayoutContext) -> Int? {
        guard let inputs = inputs(of: row.key, in: list), let whole = drawnListInputs else { return nil }
        var hasher = Hasher()
        hasher.combine(metal)
        hasher.combine(inputs)
        hasher.combine(whole)
        let hovered = list.hoveredKey == row.key && list.drag == nil
        hasher.combine(hovered)
        hasher.combine(hovered && list.hoverSetByScroll)
        hasher.combine(list.suppressHoverEffects)
        hasher.combine(list.selectedRowKey == row.key)
        hasher.combine(list.inlineRename.session?.key == row.key)
        hasher.combine(lastMarks[row.key] ?? 0)
        hasher.combine(list.effectiveAppearance.name.rawValue)
        hasher.combine(context.appearance)
        hasher.combine(context.scale)
        hasher.combine(context.width)
        return hasher.finalize()
    }
}
