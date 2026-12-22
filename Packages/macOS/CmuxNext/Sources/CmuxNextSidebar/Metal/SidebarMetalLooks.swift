import AppKit
import CmuxMetalListCore

/// Each drawn workspace row's and group header's drawing, kept by everything the drawing reads (`look`): a row drawn
/// again as it was before (the hover left it, a status went back, a drop mark cleared) replays what it drew then
/// (`ListDisplayBuilder.replay`) instead of configuring, laying out, displaying and compiling a row view again.
///
/// In a fling with the pointer over the list, every row the hover crosses is laid out twice, as the hover comes and as it
/// goes: about 3.5 row layouts a frame for n5000 on cmux19 (Metal CPU p95 9.0 ms, today's views 6.9), each mostly AppKit
/// layout and display of the template (`settle`). The second of those is a replay.
///
/// Kept by the look itself (`SidebarMetalLook`, `SidebarMetalLineLook`), never by a hash of it: two looks whose hashes
/// met replayed one row's drawing in the other's slot.
@MainActor final class SidebarMetalLooks<Look: Hashable> {
    /// Recordings are a row's primitives (a few kilobytes): enough for every held row in a few looks each.
    static var limits: ListLRUCache<Look, ListDisplayRecording>.Limits { .init(bytes: 16 << 20, count: 2_048) }
    private let cache = ListLRUCache<Look, ListDisplayRecording>(limits: limits)
    /// Rows drawn from a recording, and rows recorded (the bench's counters).
    private(set) var replayed = 0, recorded = 0

    var count: Int { cache.count }
    var bytes: Int { cache.totalCost }

    func recording(for look: Look) -> ListDisplayRecording? {
        guard let recording = cache.value(for: look) else { return nil }
        replayed += 1
        return recording
    }

    func keep(_ recording: ListDisplayRecording, for look: Look) {
        cache.insert(recording, for: look, cost: recording.cost)
        recorded += 1
    }

    /// Something every row reads changed (the look, the theme, a lost picture, the list-wide inputs): no recording holds.
    func removeAll() { cache.removeAll() }

    // A generic main-actor class's isolated deinit crashes the Release optimizer (swift-frontend 6.3.3): nothing to
    // clean up here.
    nonisolated deinit {}
}

/// Everything a row's drawing reads (`SidebarMetalList.look(of:row:in:context:)`), as values.
struct SidebarMetalLook: Hashable {
    var row: SidebarMetalRow
    var inputs: SidebarMetalInputs
    var whole: SidebarMetalListInputs
    var hovered: Bool, hoverSetByScroll: Bool, suppressesHover: Bool, selected: Bool, renaming: Bool
    var marks: UInt8
    var appearanceName: String
    var appearance: ListAppearance
    var scale: CGFloat
    var width: CGFloat
}

/// Everything a group line slice's drawing reads (`SidebarMetalList.drawLine`).
struct SidebarMetalLineLook: Hashable {
    var slice: SidebarMetalLineSlice
    var appearanceName: String?
    var appearance: ListAppearance
    var scale: CGFloat
}

extension SidebarMetalList {
    /// Everything `row`'s drawing reads now: the Metal row (its frame, slot and line slices), what the row shows of the
    /// model (`inputs(of:in:)`) and of the whole list (`drawnListInputs`), the states `configure` gives its view, its
    /// marks, and the drawing context. Nil for a row that has no inputs of its own (it is never replayed).
    func look(of metal: SidebarMetalRow, row: SidebarRow, in list: SidebarListView, context: ListLayoutContext) -> SidebarMetalLook? {
        guard let inputs = inputs(of: row.key, in: list), let whole = drawnListInputs else { return nil }
        let hovered = list.hoveredKey == row.key && list.drag == nil
        return SidebarMetalLook(
            row: metal, inputs: inputs, whole: whole, hovered: hovered, hoverSetByScroll: hovered && list.hoverSetByScroll,
            suppressesHover: list.suppressHoverEffects, selected: list.selectedRowKey == row.key,
            renaming: list.inlineRename.session?.key == row.key, marks: lastMarks[row.key] ?? 0,
            appearanceName: list.effectiveAppearance.name.rawValue, appearance: context.appearance, scale: context.scale,
            width: context.width)
    }
}
