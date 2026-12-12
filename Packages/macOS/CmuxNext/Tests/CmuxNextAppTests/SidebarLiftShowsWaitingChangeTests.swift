import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A change of the rows that nobody in this window asked for waits while the pointer is over the rows
/// (calm-sidebar-movement: rows never jump under the pointer), and then the pointer lifts a row instead of leaving.
/// The lift makes its base from the model's rows, so its first look showed the change that waited on the drag's
/// spring: every row that had changed its place slid there through the rows between, under the card (user's frame
/// rule, 2026-12-07: "No incomprehensible state."). Now the change shows first, in one step, as it would have when
/// the pointer left, and the lift reads the rows it shows; the card stays under the pointer at the place in the row
/// the press went down at, wherever the change put that row.
///
/// The list is `SidebarRowDragRebaseTests`' (loose `w1` to `w4` over group `g`, on the document's drag). Counts of
/// reloads and of rows with a spring running, and the card's place against the pointer's; no times.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarLiftShowsWaitingChangeTests {
    typealias D = SidebarRowEdgeReorderDocDragTests
    typealias R = SidebarRowDragRebaseTests

    /// The rows, but for `lifted`, that a spring is moving now by more than a point up or down.
    static func sprung(_ list: SidebarListView, but lifted: SidebarRowKey) -> [SidebarRowKey] {
        list.rowViews.compactMap { key, view -> SidebarRowKey? in
            guard key != lifted, let layer = view.layer else { return nil }
            let moves = (layer.animationKeys() ?? []).contains { name in
                guard let spring = layer.animation(forKey: name) as? CABasicAnimation, spring.keyPath == "position" else { return false }
                return abs((spring.fromValue as? NSValue)?.pointValue.y ?? .infinity) > 1
            }
            return moves ? key : nil
        }
    }

    /// `w4` goes to the top while the pointer rests over the rows (its chat took a turn): the list shows the rows as
    /// they were. `w2` is then pressed where the list shows it and lifted. The lift shows the change by one reload
    /// before it reads the rows, moves no row on a spring, and holds the card under the pointer though `w2`'s place
    /// in the list is now one row down.
    @Test func aChangeThatWaitedForThePointerShowsInOneStepAtTheLift() throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        list.pointerIsOverList = { _ in true }
        var sections = list.model.sections
        let turned = sections[0].nodes.remove(at: 3)
        sections[0].nodes.insert(turned, at: 0)
        list.model.sections = sections
        let shown = list.showModelChange(animates: true)
        try #require(!shown && list.holdsModelChange, "fixture: the change did not wait for the pointer")
        try #require(R.shown(list).first == "w1", "fixture: the list shows the change that waits: \(R.shown(list))")

        let w2 = try D.row(list, "w2")
        let grab = w2.height / 3
        let press = SidebarPress(key: w2.key, point: NSPoint(x: 80, y: list.frame(for: w2).minY + grab))
        let pointer = list.convert(press.point, to: nil)
        list.press = press
        let reloads = SidebarPerfCounters.count(.listReloads)
        list.beginDrag(press)
        let drag = try #require(list.drag, "the row did not lift")

        let shownAtLift = SidebarPerfCounters.count(.listReloads) - reloads
        let sprung = Self.sprung(list, but: w2.key)
        print("LIFT-WAITING-CHANGE reloads at the lift=\(shownAtLift) rows on a spring after it=\(sprung.count) change still waits=\(list.holdsModelChange)")
        #expect(shownAtLift == 1, "the lift showed the change that waited by \(shownAtLift) reloads, not by one before its base")
        #expect(!list.holdsModelChange, "a change still waits after a lift whose base is the model's rows")
        #expect(sprung.isEmpty, "the lift's first look moves \(sprung.count) rows on a spring: \(sprung)")

        list.updateDrag(windowPoint: pointer)
        let at = list.convert(pointer, from: nil)
        #expect(abs(drag.lift.frame.minY - (at.y - grab)) < 0.5,
                "the card's top is at \(drag.lift.frame.minY), not \(at.y - grab): it is not under the pointer where the press took the row")
    }
}
