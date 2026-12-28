import AppKit

// A HELD DRAG AND THE ROWS THAT CHANGE UNDER IT. A change of the rows that nobody in this window asked for (a chat
// takes a turn and moves place, an agent opens a workspace) reached a held drag as a whole reload, in the turn of one
// frame of the carry: every row's cache taken again, the list laid out for the look, the rows applied, then the drag's
// base laid out again with its look and its hit geometry, and the drop read again (user, 2026-12-08, of a session
// whose chats take turns: "workspace dragging while scrolling fast is alright but there are still some lost frames
// ... we need to make it perfectly smooth."). And once any row was patched in place (a status, a step: many a
// second) a row drag on the document no longer spliced its look: each new slot laid the whole list out, since the
// base's key holds the rows' content revision and that drag makes its base again only with its hit geometry.
//
// Now a held drag stands on its base until the release:
// - a change nobody here asked for waits under it, as it waits under a resting pointer (`holdsModelChange`,
//   calm-sidebar-movement: rows never jump under the pointer). The drag's looks come from its own base (a group
//   drag's frozen plan, a row drag's `SidebarDragLook`), which reads no row of the model;
// - a row patched in place keeps the look: its new content is laid over each look the base makes (`patched`);
// - the release shows the change first, in one step, then opens the gap again beside the rows it was shown between
//   and reads the drop with the card over it (`showChangeHeldUnderDrag`): the row lands between the neighbours the
//   person saw. A group's drop, and one with no gap open, is read where the card is, as a change that showed was;
// - a look the base does not draw (no slot, the band, a state the splice leaves to a full layout), a zone that opens
//   and a base that is made again show the change first, by the reload that showed it before.
// A change the user asked for while the drag is held, and one that takes the dragged rows away, show at once as
// before. A request made before the lift does not make a change the user's: the drop before this carry opens the two
// seconds in which any change counts as asked for (`SidebarModel.followsUserIntent`), and they reach into the carry.
// `CMUX_NEXT_SIDEBAR_HELD_DRAG_CHANGE=0` in the app's environment turns all of it off.

/// A list's standing of its held drag through row changes (`SidebarListView.heldDrag`).
struct SidebarHeldDragChange {
    /// What the app's environment asks for, read once: on unless it says 0.
    static let asked = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_HELD_DRAG_CHANGE"] != "0"
    /// Whether this list holds changes under its drags: the environment's word, or a test's for its own list.
    var isOn = SidebarHeldDragChange.asked
    /// While this says yes (`SidebarFill`), no change waits for the pointer.
    var fills: @MainActor () -> Bool = { false }
    /// The drag the waiting change waits under; nil when it waits for the pointer alone.
    weak var drag: SidebarListDrag?
    /// The list's running drag, and the user's last request (`SidebarModel.userIntentAt`) as it stood at its lift.
    private(set) weak var lifted: SidebarListDrag?
    private(set) var askedAtLift: ContinuousClock.Instant?
    /// The list's drag changed (`SidebarListView.drag`): a lift, or a drag's end.
    mutating func runs(_ drag: SidebarListDrag?, asked: ContinuousClock.Instant?) {
        lifted = drag
        askedAtLift = asked
    }
    /// The running drag's base as `dragBase` last made it: its key, and the rows' structure it was made from
    /// (`SidebarModel.sectionsRevision`).
    private(set) var base: SidebarDragBaseKey?
    private(set) var rows: UInt64 = 0
    /// The rows patched in place since that base was made, with the content they show.
    var patched: [SidebarRowKey: WorkspaceRowContent] = [:]
    /// A base was made: no row is patched since.
    mutating func made(_ key: SidebarDragBaseKey, rows: UInt64) {
        base = key
        self.rows = rows
        patched.removeAll(keepingCapacity: true)
    }
}

/// A sidebar being filled (the app: Classic's workspaces coming back) shows its rows also under a resting pointer.
/// The hold keeps rows from jumping under a reader; a restore only fills the list, and held back it left the sidebar at
/// its first rows, its groups at "0 workspaces", beside a progress bar at 100%.
@MainActor public struct SidebarFill {
    public init() {}
    /// `view`'s changes wait for no pointer while `filling` says yes; a held drag still holds them.
    public static func shows(in view: SidebarView, while filling: @escaping @MainActor () -> Bool) { view.list.heldDrag.fills = filling }
}

/// Where a held row drag stood when its release came (`SidebarListView.slotStood`).
private struct SidebarHeldSlot {
    /// The place its gap is open at, among the rows of the drag's base.
    var place: DropPosition
    /// The gap's top on screen: under the top of the list's visible part.
    var gap: CGFloat
    /// The sibling right before the place in the drag's base, and the one right after it.
    var above: SidebarRowKey?
    var under: SidebarRowKey?
}

extension SidebarListViewComponents {
    /// Whether a change waits under the running drag. One that waited for the pointer alone when the drag lifted
    /// does not count: that lift made its base from the model's rows, as before.
    var holdsChangeUnderDrag: Bool { holdsModelChange && drag != nil && heldDrag.drag === drag }

    /// Whether a change nobody here asked for waits under `drag` (`holdsModelChangeNow`): the drag stands on a base
    /// that draws its looks without the model, and the change leaves the drag its rows. A drag over the band and a
    /// tile's or a listed item's (their looks are laid out from the model) show it at once, and so does a change that
    /// took the dragged rows: its reload cancels the drag.
    func holdsChange(under drag: Drag) -> Bool {
        guard heldDrag.isOn, drag.pinTarget == nil, drag.tileSource == nil, drag.isValid(in: model) else { return false }
        if drag.group != nil { return true }
        guard case .workspaces = drag.payload, let base = drag.base, base.look != nil else { return false }
        return keepsBase(drag, base.key)
    }

    /// Whether the user's last request is one made before the running drag lifted (as a rule the drop or the cancel
    /// of the drag before it): a change that lands under the drag is then no more the user's than any other, and
    /// waits like one (`showModelChange`). A request made while the drag is held is a new one: its change shows.
    var askedBeforeLift: Bool {
        guard heldDrag.isOn, let drag, heldDrag.lifted === drag else { return false }
        return model.userIntentAt == heldDrag.askedAtLift
    }

    /// Whether a base made with `made` is still the drag's but for the rows: the same reloads, width, metrics, order
    /// rule, open zone and drop tunables (`SidebarDragBaseKey`).
    func keepsBase(_ drag: Drag, _ made: SidebarDragBaseKey) -> Bool {
        var now = dragBaseKey(drag)
        now.content = made.content
        return now == made
    }

    /// For `dragBase` while a change waits under the drag: the base as it stands, which the list draws. A base that
    /// has to be made again (other blocks, another zone or width) shows the change first; nil then, and when no
    /// change waits: the caller goes on as before.
    func baseUnderHeldChange(_ drag: Drag) -> (layout: SidebarLayout, rules: DropResolver.DragRules?)? {
        guard holdsChangeUnderDrag else { return nil }
        if let base = drag.base, keepsBase(drag, base.key) { return (base.layout, base.rules) }
        showChangeHeldUnderDrag()
        return nil
    }

    /// The running drag's look while a change waits under it, drawn from the drag's own base: a group drag's plan at
    /// its slot, a row drag's base with the rows at the slot (`SidebarDragLook`) and the content of each row patched
    /// since. Nil where the base does not draw the look: `showDragLayout` shows the change first.
    func heldDragLook(_ drag: Drag) -> SidebarLayout? {
        drag.haptics.update(SidebarDragSlot(drag)) // as every drag look (`displayLayout`)
        if let group = drag.group { return group.layout }
        guard let position = slotShown(for: drag), let base = drag.base, keepsBase(drag, base.key),
              let layout = base.look?.layout(to: position, metrics: metrics) else { return nil }
        return withPatches(layout, of: base.key)
    }

    /// A row patched in place under the running drag (`patchRowsNow`: a new content at the height it had): the drag's
    /// base still holds what the row showed when the base was made, so each look spliced from it takes the new
    /// content (`withPatches`). A list without the switch keeps none: its base is not used after a patch.
    func keepPatch(_ content: WorkspaceRowContent, for key: SidebarRowKey) {
        guard heldDrag.isOn, let base = drag?.base, base.look != nil, heldDrag.base == base.key else { return }
        heldDrag.patched[key] = content
    }

    /// Whether a look spliced from the drag's base (made with `made`) shows the rows the model holds. With the switch:
    /// while the rows keep their structure and the list its reloads, through rows patched in place (`withPatches`
    /// lays their content over the look). Without it: only while no row was written, as before.
    func looksFromBase(_ drag: Drag, _ made: SidebarDragBaseKey) -> Bool {
        guard heldDrag.isOn, heldDrag.base == made, heldDrag.rows == model.sectionsRevision else { return made == dragBaseKey(drag) }
        return keepsBase(drag, made)
    }

    /// `layout`, a look spliced from the base made with `key`, with the content of the rows patched since.
    func withPatches(_ layout: SidebarLayout, of key: SidebarDragBaseKey) -> SidebarLayout {
        guard heldDrag.base == key, !heldDrag.patched.isEmpty else { return layout }
        var layout = layout
        for (row, content) in heldDrag.patched { layout.setContent(content, for: row) }
        return layout
    }

    /// At a reload's start: a change waited under the running drag, so the drag's hit geometry and its last read are
    /// of the rows before it. The reload makes the geometry again and reads the drop again (`rebaseRowDrag`), as it
    /// does for a change that showed at once.
    func staleHeldDrag() {
        guard holdsChangeUnderDrag, let drag else { return }
        drag.docGeometry = nil
        // A revision the model does not have now: the last read is of other rows than this reload shows. None before
        // the first move: nothing was read.
        if drag.readRevision != nil { drag.readRevision = model.sectionsRevision &- 1 }
    }

    /// Shows a change that waits under the running drag, in one step, by the reload that showed it before; nothing
    /// when none waits. `anchored`, for the release (`finishDrag`): the gap then opens again beside the rows it was
    /// shown between, and the drop is read with the card over it. A row that opened or closed above the gap moves
    /// those rows under a card that keeps its place on screen, and the reload's own read, at the pointer, lands the
    /// row one place from the gap the person let go over. While the button is down the card stays under the pointer.
    func showChangeHeldUnderDrag(anchored: Bool = false) {
        guard holdsChangeUnderDrag, let drag else { return }
        let stood = anchored ? slotStood(drag) : nil
        reload(animated: false, fromModel: true)
        // No gap to keep, or the change took the dragged rows (the reload cancelled the drag).
        guard let stood, self.drag === drag else { return }
        stand(drag, in: stood)
    }

    /// The place right before `row` among its siblings, as a drop's look names it (`SidebarDocDrag.display`): a
    /// workspace's or a listed item's among its list's or its group's rows, a top-level group's among its section's.
    /// None for a row that is no such sibling (a header of a section, a folder or a status, a fold's row, a block).
    private static func place(before row: SidebarRow) -> DropPosition? {
        switch row.key {
        case .workspace, .item: return DropPosition(section: row.section, group: row.group, index: row.siblingIndex)
        case .group: return row.depth == 0 ? DropPosition(section: row.section, index: row.siblingIndex) : nil
        default: return nil
        }
    }

    /// Where a held row drag stands, read before its release shows the change that waited. Nil for a drag with no gap
    /// open among the list's rows (a group's, one over the band, a block, a row's middle or another machine's list,
    /// one that has not moved), and for a gap with no sibling on either side in the drag's base.
    private func slotStood(_ drag: Drag) -> SidebarHeldSlot? {
        guard drag.group == nil, drag.pinTarget == nil, drag.blockTarget == nil, drag.chatMove == nil, !drag.removesOnDrop,
              drag.readRevision != nil, case let .position(place)? = drag.target, let base = drag.base?.layout,
              let gap = displayed.gapY else { return nil }
        var stood = SidebarHeldSlot(place: place, gap: gap - visibleRect.minY)
        for row in base.rows where !drag.hiddenKeys.contains(row.key) {
            guard let before = Self.place(before: row), before.section == place.section, before.group == place.group else { continue }
            if before.index == place.index {
                stood.under = row.key
            } else if before.index == place.index - 1 {
                stood.above = row.key
            }
        }
        return stood.above == nil && stood.under == nil ? nil : stood
    }

    /// After the release's reload: opens the gap beside the sibling it stood over (the one under it; gone from the
    /// gap's list, the one above it) among the rows the model has now, moves the card as far as the gap moved on
    /// screen, and reads the drop there. With neither sibling left in that list the reload's read stands.
    private func stand(_ drag: Drag, in stood: SidebarHeldSlot) {
        let base = dragBase(drag).layout // of the rows this reload shows; the read below uses the same one
        func beside(_ key: SidebarRowKey?, after: Bool) -> DropPosition? {
            guard let key, let row = base.row(for: key), var place = Self.place(before: row),
                  place.section == stood.place.section, place.group == stood.place.group else { return nil }
            if after { place.index += 1 }
            return place
        }
        guard let place = beside(stood.under, after: false) ?? beside(stood.above, after: true) else { return }
        (drag.target, drag.blockTarget) = (.position(place), nil)
        showDragLayout()
        var point = convert(drag.lastWindowPoint, from: nil)
        let visible = visibleRect
        // The card over its gap as it was; where that is outside the list's visible part, the card stays.
        if let gap = displayed.gapY {
            let y = point.y + gap - visible.minY - stood.gap
            if y > visible.minY, y < visible.maxY { point.y = y }
        }
        drag.lastY = point.y // the rows moved, not the hand: the way the card was going stays
        drag.forgetTurn()
        drag.readRevision = model.sectionsRevision &- 1 // a place this read refuses keeps no drop of the rows before
        updateDrag(windowPoint: convert(point, to: nil))
    }
}
