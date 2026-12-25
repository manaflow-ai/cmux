import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A change of the rows that nobody in this window asked for lands while a drag is held (a chat takes a turn and
/// moves place, an agent opens a workspace). user, 2026-12-08: "workspace dragging while scrolling fast is alright
/// but there are still some lost frames ... we need to make it perfectly smooth." Each such change reloaded the list
/// under the drag and laid it out twice. It waits under the drag now (`SidebarListView+HeldDragChange`): no reload
/// and no row laid out while the card is carried, and the release shows it and lands the row between the rows its
/// gap was shown between. A request of the user's from before the lift (the drop before this carry) does not make
/// the change the user's. Counts of reloads and of rows laid out (`list_reloads`, `layout_rows`), not times.
///
/// The list is `SidebarRowDragRebaseTests`' (loose `w1` to `w4` over group `g` of `m1`, `m2`, on the document's
/// drag, in a root that holds the list's top where it is).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarHeldDragChangeTests {
    typealias D = SidebarRowEdgeReorderDocDragTests
    typealias R = SidebarRowDragRebaseTests

    /// Sets the machine list's rows as `edit` leaves them and shows the set as the sidebar's observer of a structural
    /// change does, with no request of the user's before it. Whether the list showed it.
    static func change(_ list: SidebarListView, _ edit: (inout [SidebarNode]) -> Void) -> Bool {
        var sections = list.model.sections
        edit(&sections[0].nodes)
        list.model.sections = sections
        return list.showModelChange(animates: false)
    }

    static func counts() -> (reloads: Int, rows: Int) {
        (SidebarPerfCounters.count(.listReloads), SidebarPerfCounters.count(.layoutRows))
    }

    static func opened(_ id: String) -> SidebarNode { .workspace(SidebarWorkspace(id: WorkspaceID(id), title: id)) }

    /// Moves the held card so that its bottom is 1 pt below the middle of workspace `id`'s row: the gap opens after it.
    static func carry(_ list: SidebarListView, under id: String) throws {
        let row = try D.row(list, id)
        let drag = try #require(list.drag, "no drag is held")
        var point = list.convert(drag.lastWindowPoint, from: nil)
        point.y += row.y + row.height / 2 + 1 - drag.lift.frame.maxY
        list.updateDrag(windowPoint: list.convert(point, to: nil))
    }

    /// A workspace opens at the top while `w1` is held after `w2`: the list is not reloaded and lays out no row, the
    /// carry goes on over the rows it shows, and the release shows the new row and lands `w1` after the row its gap
    /// was under. Read at the pointer instead, the drop landed one row higher: the rows had moved down under the card.
    @Test func aChangeNobodyAskedForWaitsUnderAHeldRowDragUntilTheRelease() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        try R.holdW1AfterW2(list)
        try #require(list.heldDrag.isOn && !list.model.followsUserIntent, "fixture: the change would show at once")
        let look = R.shown(list)
        let before = Self.counts()

        let shown = Self.change(list) { $0.insert(Self.opened("n"), at: 0) }

        let landed = Self.counts()
        #expect(!shown && list.holdsModelChange, "the change did not wait under the held drag")
        #expect(landed.reloads == before.reloads, "the change reloaded the list \(landed.reloads - before.reloads) times under the drag")
        #expect(landed.rows == before.rows, "the change laid out \(landed.rows - before.rows) rows under the held drag")
        #expect(R.shown(list) == look, "the rows changed under the held drag: \(R.shown(list))")

        // One slot down: the look is the drag's own base's, with no row of the model's new set.
        let rows = list.displayed.rows.count
        try Self.carry(list, under: "w3")
        let carried = Self.counts()
        print("HELD-DRAG-CHANGE row: list rows=\(rows) reloads under the drag=\(carried.reloads - before.reloads) "
            + "rows laid out by the change=\(landed.rows - before.rows) by the next slot=\(carried.rows - landed.rows)")
        #expect(carried.reloads == before.reloads, "a new slot reloaded the list while the change waited")
        #expect(carried.rows - landed.rows < rows, "a new slot laid out \(carried.rows - landed.rows) rows of \(rows)")
        #expect(R.shown(list) == ["w2", "w3", "w1", "w4", "m1", "m2"], "the look under the waiting change: \(R.shown(list))")

        D.drop(list)
        #expect(list.drag == nil && !list.holdsModelChange, "the release did not end the drag and show the change")
        #expect(list.displayed.row(for: .workspace(WorkspaceID("n"))) != nil, "the release does not show the row that opened")
        #expect(drops.targets.count == 1, "the drop sent \(drops.targets)")
        #expect(R.rows(of: list, after: drops.targets.first, moving: "w1") == ["n", "w2", "w3", "w1", "w4", "m1", "m2"],
                "the drop \(drops.targets) does not land the row between the rows its gap was shown between")
    }

    /// The row above the gap closes while the change waits: the release names no row that is gone, and the dragged
    /// row lands over the row its gap was over (here its own place: nothing is sent).
    @Test func aRowThatClosedBesideTheGapIsNotNamedByTheRelease() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        try R.holdW1AfterW2(list)

        let shown = Self.change(list) { $0.removeAll { R.isRow($0, "w2") } }

        #expect(!shown && list.drag != nil, "the close of another row did not wait under the held drag")
        #expect(R.shown(list).contains("w2"), "the closed row left the list under the held drag")
        D.drop(list)
        #expect(drops.targets.count <= 1, "the drop sent \(drops.targets)")
        #expect(drops.targets.allSatisfy { $0.before != "w_w2" && $0.after != "w_w2" },
                "the drop is beside the row that closed: \(drops.targets)")
        #expect(list.drag == nil && !R.shown(list).contains("w2"), "the release did not end the drag and show the close")
        #expect(R.rows(of: list, after: drops.targets.first, moving: "w1") == ["w1", "w3", "w4", "m1", "m2"],
                "the drop \(drops.targets) does not land the row over the row its gap was over")
    }

    /// The drop before this carry was the user's, and its two seconds reach into the carry: a change that lands in
    /// them waits under the drag like any other. Before, every drag lifted soon after a drop took each such change
    /// as a reload.
    @Test func aRequestFromBeforeTheLiftDoesNotMakeAChangeTheUsers() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        list.model.noteUserIntent() // as the drop of the drag before this one notes it
        try R.holdW1AfterW2(list)
        try #require(list.model.followsUserIntent, "fixture: the user's request is too old to count")
        let before = Self.counts()

        let shown = Self.change(list) { $0.insert(Self.opened("n"), at: 0) }

        #expect(!shown && list.holdsModelChange, "the change did not wait under the drag lifted after the user's request")
        #expect(Self.counts().reloads == before.reloads, "the change reloaded the list under the held drag")
        D.drop(list)
        #expect(list.drag == nil && R.shown(list).contains("n"), "the release did not show the change")
    }

    /// A change the user asked for shows at once under a held drag, as before, and so does one that takes the dragged
    /// row away: its reload ends the drag.
    @Test func aChangeOfTheUsersAndOneThatTakesTheDraggedRowShowAtOnce() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        try R.holdW1AfterW2(list)

        list.model.noteUserIntent()
        let before = Self.counts()
        let own = Self.change(list) { $0.insert(Self.opened("n"), at: 0) }
        #expect(own, "the user's own change waited under the held drag")
        #expect(Self.counts().reloads == before.reloads + 1 && R.shown(list).contains("n"), "the user's change is not shown")
        #expect(list.drag != nil, "the user's change ended the drag")

        list.model.userIntentAt = nil // the window after the user's request is over
        let closed = Self.change(list) { $0.removeAll { R.isRow($0, "w1") } }
        #expect(closed, "the close of the dragged row waited under its drag")
        #expect(list.drag == nil, "the dragged row closed and its drag is still held")
        if let landing = list.landing { list.finishLand(landing, then: nil) }
    }

    /// With the switch off the list reloads under the held drag, as it did.
    @Test func withTheSwitchOffTheChangeShowsAtOnce() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        list.heldDrag.isOn = false
        try R.holdW1AfterW2(list)
        let before = Self.counts()
        let shown = Self.change(list) { $0.insert(Self.opened("n"), at: 0) }
        #expect(shown, "the change waited with the switch off")
        #expect(Self.counts().reloads == before.reloads + 1 && R.shown(list).contains("n"), "the change is not shown")
        D.drop(list)
    }

    /// A held group: rows that trade places elsewhere wait under it too, and a cancel shows them.
    @Test func aChangeWaitsUnderAHeldGroupDrag() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        _ = try SidebarGroupLiftBaseTests.lift(GroupID("g"), in: list)
        try #require(!list.model.followsUserIntent, "fixture: the change would show at once")
        let before = Self.counts()

        let shown = Self.change(list) { $0.swapAt(0, 1) }

        let landed = Self.counts()
        print("HELD-DRAG-CHANGE group: reloads=\(landed.reloads - before.reloads) rows laid out=\(landed.rows - before.rows)")
        #expect(!shown && list.holdsModelChange, "the change did not wait under the held group")
        #expect(landed.reloads == before.reloads && landed.rows == before.rows,
                "the change cost \(landed.reloads - before.reloads) reloads and \(landed.rows - before.rows) rows laid out")
        SidebarGroupLiftBaseTests.end(list)
        #expect(list.drag == nil && !list.holdsModelChange, "the cancel did not show the change")
        #expect(R.shown(list) == ["w2", "w1", "w3", "w4", "m1", "m2"], "after the cancel the list shows \(R.shown(list))")
    }

    /// A row patched in place (a title, a status: many a second) keeps the drag's look: the next slot is spliced from
    /// the drag's base as the slot before the patch was, not laid out in full, and shows the row's new content. Both
    /// slots are reached going down, so no turn back is weighed.
    @Test func aRowPatchedInPlaceKeepsTheDragsLook() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        try R.holdW1AfterW2(list)
        let rows = list.displayed.rows.count
        var before = Self.counts()
        try Self.carry(list, under: "w3")
        let spliced = Self.counts().rows - before.rows
        try #require(spliced < rows, "fixture: this list's look is laid out in full (\(spliced) of \(rows) rows)")

        let key = SidebarRowKey.workspace(WorkspaceID("w2"))
        let old = list.displayed.row(for: key)?.content
        // A row's content carries no title (the row view reads it from the workspace), so a rename alone leaves the
        // content equal; the patch also tints the row (the default glass style), which the content carries at the
        // same height.
        var renamed = SidebarWorkspace(id: WorkspaceID("w2"), title: "renamed")
        renamed.color = .red
        try #require(list.model.patchWorkspaces([renamed]), "fixture: the row was not patched in place")
        let patched = list.displayed.row(for: key)?.content
        try #require(patched != nil && patched != old, "fixture: the patch did not change what the row shows")

        before = Self.counts()
        try Self.carry(list, under: "w4")
        let after = Self.counts()
        print("HELD-DRAG-CHANGE patch: list rows=\(rows) rows laid out by a slot before the patch=\(spliced) after it=\(after.rows - before.rows)")
        #expect(R.shown(list) == ["w2", "w3", "w4", "w1", "m1", "m2"], "the slot did not change: \(R.shown(list))")
        #expect(after.reloads == before.reloads, "a slot after the patch reloaded the list")
        #expect(after.rows - before.rows <= spliced, "a slot after the patch laid out \(after.rows - before.rows) rows; before it, \(spliced)")
        #expect(list.displayed.row(for: key)?.content == patched, "the look shows the row as it was before its patch")
        D.drop(list)
    }
}
