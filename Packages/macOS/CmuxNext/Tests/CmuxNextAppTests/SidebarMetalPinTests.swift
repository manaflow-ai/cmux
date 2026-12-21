import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// A pin moves one row: the Metal list lays out that row, the rows a move brings on screen and the headers (which roll
/// up their members), not every row on screen. Each row keeps its drawing while it only moves, and while the group line
/// beside it only grows or shrinks somewhere off its slot (`SidebarMetalLineSlice.drawn`).
///
/// Regression: each line slice held the group line's whole frame, so a pin out of a group (or an insert into one)
/// changed every member's slice and laid out every member on screen again: 699 rows over 23 applies in the bench's
/// n5000 pin on cmux19, main thread 42 ms per frame at p95.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalPinTests {
    @Test func aPinAt5000RowsLaysOutOnlyTheRowsItMoves() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            NSApp.appearance = nil
        }
        ListBenchAppearance.begin("light")
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n5000"), "no n5000 fixture"))
        try SidebarMetalStuckFoldTests.settleHost(subject)
        subject.scrollOffset = (subject.contentHeight - subject.viewportHeight) / 2
        settle(metal)

        let shown = metal.view.engine.lastFrame.rows
        let headers = shown.filter { !$0.id.hasPrefix("w:") }.count
        let ids = subject.visibleWorkspaces().filter { !$0.pinned }.prefix(5).map(\.id)
        try #require(shown.count >= 12 && ids.count == 5, "the n5000 pose shows \(shown.count) rows, \(ids.count) to pin")

        let before = metal.view.engine.counters.rowsLaidOut
        for (id, pinned) in ids.map({ ($0, true) }) + ids.map({ ($0, false) }) {
            subject.setPinned(id, pinned: pinned)
            settle(metal)
        }
        let relaid = metal.view.engine.counters.rowsLaidOut - before
        let changes = ids.count * 2
        print("METALPIN shown=\(shown.count) headers=\(headers) changes=\(changes) relaid=\(relaid) "
              + "estimated=\(metal.view.engine.counters.heightsEstimated) blank=\(metal.view.engine.lastFrame.blankRows)")
        #expect(relaid <= changes * (headers + 4),
                "\(changes) pins laid out \(relaid) rows (\(shown.count) on screen, \(headers) of them headers)")
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing after the pins")
    }

    /// One run loop turn for the list's apply, then the Metal list's flush and a frame.
    private func settle(_ metal: SidebarMetalList) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        metal.flush()
        _ = metal.view.surface.renderImage()
    }
}
