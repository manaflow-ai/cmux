import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextLayout
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// A tab that changes panes together with a layout change (its drop closes the pane it left, or makes the pane it goes
/// to) changes panes in the frame that shows that layout change, not a frame before it and not a frame after it.
///
/// A user's film of a pane's only tab dropped into another pane's strip, at 60 frames a second: in the frame after the
/// release the pane it left is blank and the tab's content is already in the other pane; for two more frames that pane
/// still stands there, blank, with a lone + in its strip; then it closes. His rule: never an empty pane, and a pane whose
/// last tab leaves goes at once. The cause: the tab's content changed panes in the drop's turn, while the close, which
/// resizes the other pane, shows at a later frame tick, once that pane's terminal has drawn at its new size (a terminal
/// and its pane change in one frame). So the old layout stayed on screen for those ticks with one pane already emptied.
///
/// The app's own pieces run, on an offline store (`PaneDropRig`): its `WorkspaceContentController`, its
/// `PaneController`s, the content cache that reparents a moved tab's one view, the layout and its frame ticks. The
/// test is the clock, and reads each frame from the views right after it. No timer, no screen capture, no wait.
@MainActor
@Suite(.serialized, .closesItsWindows) struct TabChangesPanesAtItsPassTests {
    typealias Dropped = PaneCommitMotionTests.Dropped

    /// The refreshes between the drop and the frame that shows the source pane's close in which that pane shows no
    /// content, or a lone + in its strip: none. And the frame that shows the close has the tab's content in the pane
    /// it was dropped into. The drop is made as `TabMoves.move` makes it (the tab's leaving marked, the move's intent in
    /// the store, then the emptied pane's close shown by the app), and then each pane's strip takes its record and each
    /// strip view its model, as their observations do, in either order.
    ///
    /// Red before: the source pane showed no content from the drop's own turn, for every frame until its close showed.
    @Test(arguments: [Dropped.terminal, .chromiumPage], [true, false])
    func aPaneEmptiedByADropIntoAStripKeepsItsTabUntilTheFrameThatClosesIt(_ dropped: Dropped, sourceHearsFirst: Bool) throws {
        let rig = try PaneDropRig(dropped, .join)
        defer { rig.close() }
        let key = rig.movedKey
        let source = try #require(rig.content.panes.values.first { $0.pane.handle == PaneDropRig.pane(1) }, "SETUP: the source pane is not mounted")
        let target = try #require(rig.target, "SETUP: the pane the tab is dropped into is not mounted")
        let screen = try #require(rig.root.screenViews.values.first { !$0.isHidden }, "SETUP: no screen shows")
        let host = try #require(rig.root.context.hosts[source.layoutPaneID], "SETUP: the source pane has no host")
        let tab = try #require(rig.store.tab(surface: PaneDropRig.movedSurface), "SETUP: the store has no tab to drop")
        try #require(source.currentTabKey == key && source.view.hostsContent, "SETUP: the source pane does not show its tab before the drop")

        let leave = TabMoves.depart(tab, into: target.pane, from: source, services: rig.services)
        rig.store.intend(.moveTab(surface: PaneDropRig.movedSurface, toPane: PaneDropRig.pane(2), index: 1), transaction: .generate())
        try #require(source.pane.tabs.isEmpty && target.pane.tabs.contains { $0.id == key }, "SETUP: the move's intent did not move the tab in the store")
        _ = leave(true) { _ in }
        try #require(screen.frameInput.changeIsUnshown, "SETUP: the source pane's close showed in the drop's own turn: there is no frame between them here")
        for pane in sourceHearsFirst ? [source, target] : [target, source] { pane.syncStripFromStore() }
        target.applySelection(StripTabID(key))
        for pane in [source, target] { pane.view.stripView.syncFromModel() }

        // Each frame the screen shows before the one that shows the close: the drop's own turn, then each frame tick
        // that still waits.
        var emptied: [String] = []
        func read(_ when: String) {
            guard PaneDropRig.shows(host) else { return emptied.append("\(when): the pane is gone, before the frame that shows its close") }
            let shows = source.currentTabKey == key && source.view.hostsContent && source.currentContent?.view.window === rig.window
            if !shows { emptied.append("\(when): no content (it shows \(source.currentTabKey ?? "no tab"))") }
            if source.stripModel.showsNewTabButton, !source.view.stripView.newTabButton.isHidden { emptied.append("\(when): a lone + in its strip") }
        }
        read("the drop's turn")
        rig.commit()
        var frame = 0
        while screen.frameInput.changeIsUnshown, frame < 12 {
            frame += 1
            rig.step()
            if screen.frameInput.changeIsUnshown { read("frame \(frame)") }
            rig.commit()
        }
        try #require(!screen.frameInput.changeIsUnshown, "the source pane's close did not show in 12 frames")
        #expect(emptied.isEmpty, "\(dropped): the source pane stood empty before its close showed, in \(emptied.count) reads: \(emptied.prefix(4))")
        #expect(target.currentTabKey == key && target.surfaceStatus.contentInstalled,
                "\(dropped): frame \(frame) shows the close without the tab's content in the pane it was dropped into: it shows \(target.currentTabKey ?? "nothing")")
        #expect((rig.services.cache.presenter(of: key) as? PaneController) === target, "\(dropped): the tab's view is not the destination pane's in the frame that shows the close")
        #expect(source.currentTabKey == nil, "\(dropped): the closed pane still holds the tab it lost: \(source.currentTabKey ?? "")")
    }

    // MARK: A tab dropped on a pane's edge, out of a pane that keeps another tab

    static let staysSurface = CmuxNextDaemon.SurfaceID(rawValue: 3)

    /// p1 (the dropped tab, and with `stays` a second tab never shown) left of p2 (a terminal); after the drop p1 keeps
    /// its second tab and a new p3 under p2 has the dropped one.
    static func tree(after: Bool, stays: Bool, moved: TabSnapshot) -> DaemonTree {
        func leaf(_ id: UInt64) -> LayoutNode { .leaf(PaneDropRig.pane(id)) }
        func split(_ direction: SplitDirection, _ a: LayoutNode, _ b: LayoutNode) -> LayoutNode {
            .split(id: nil, resourceID: nil, direction: direction, ratio: 0.5, a: a, b: b)
        }
        let other = stays ? [TabSnapshot(surface: staysSurface, title: "~")] : []
        let p2 = PaneSnapshot(id: PaneDropRig.pane(2), tabs: [TabSnapshot(surface: PaneDropRig.terminalSurface, title: "~")])
        let panes = after ? [PaneSnapshot(id: PaneDropRig.pane(1), tabs: other), p2, PaneSnapshot(id: PaneDropRig.pane(3), tabs: [moved])]
            : [PaneSnapshot(id: PaneDropRig.pane(1), tabs: [moved] + other), p2]
        let layout = after ? split(.right, leaf(1), split(.down, leaf(2), leaf(3))) : split(.right, leaf(1), leaf(2))
        let column = ColumnSnapshot(id: CmuxNextDaemon.ColumnID(rawValue: 10), width: 1, layout: layout, dock: nil)
        let screen = ScreenSnapshot(id: 1, layout: layout, columns: [column], panes: panes)
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    /// The pane a drop on an edge makes has the dropped tab's content in the frame that first places it, also when the
    /// pane the tab left has to make its next tab's content first (a tab never shown), and whichever comes first after
    /// the drop, the layout's frame tick or the content's own frame: here the layout's ticks alone run.
    ///
    /// Red before: the new pane waited for the old pane's next tab on the content's own frame, so the frame that first
    /// placed it showed it with no content.
    @Test(arguments: [Dropped.terminal, .chromiumPage])
    func aNewPaneHasTheDroppedTabInTheFrameThatFirstPlacesIt(_ dropped: Dropped) throws {
        let rig = try PaneDropRig(dropped, .edgeSplit)
        defer { rig.close() }
        let key = rig.movedKey, moved = PaneDropRig.movedTab(dropped)
        let source = try #require(rig.content.panes.values.first { $0.pane.handle == PaneDropRig.pane(1) }, "SETUP: the source pane is not mounted")
        // The source pane gets a second tab, never shown: its content is not made.
        rig.store.apply(snapshot: Self.tree(after: false, stays: true, moved: moved))
        rig.content.applyCurrent()
        var settling = 0
        while settling < 240, rig.step() || settling < 3 {
            rig.commit()
            settling += 1
        }
        rig.commit()
        let staysKey = try #require(rig.store.tab(surface: Self.staysSurface)?.id, "SETUP: the store has no second tab")
        try #require(settling < 240 && source.currentTabKey == key && source.view.hostsContent, "SETUP: the source pane does not show the tab to drop: \(source.currentTabKey ?? "nothing")")
        try #require(source.existingContent(for: staysKey) == nil, "SETUP: the source pane's second tab has its content already")
        let screen = try #require(rig.root.screenViews.values.first { !$0.isHidden }, "SETUP: no screen shows")

        rig.store.apply(snapshot: Self.tree(after: true, stays: true, moved: moved))
        rig.content.applyCurrent()
        let target = try #require(rig.target, "SETUP: the pane the drop makes is not mounted")
        try #require(screen.frameInput.changeIsUnshown, "SETUP: the drop's layout showed in its own turn: the new pane is placed already")
        try #require(source.currentTabKey == key, "SETUP: the source pane let the tab go in the drop's turn, with its next tab not made")
        rig.commit()
        var frame = 0
        while screen.frameInput.changeIsUnshown, frame < 12 {
            frame += 1
            // The layout's frame tick and the frame's layout, without the content's own frame (`PaneDropRig.step` runs both).
            _ = rig.root.advanceFrame(PaneDropRig.dt)
            rig.content.contentView.layoutSubtreeIfNeeded()
            rig.commit()
        }
        try #require(!screen.frameInput.changeIsUnshown, "the drop's layout did not show in 12 frames")
        #expect(target.currentTabKey == key && target.surfaceStatus.contentInstalled,
                "\(dropped): frame \(frame) first places the new pane without the dropped tab's content: it shows \(target.currentTabKey ?? "nothing")")
        #expect((rig.services.cache.presenter(of: key) as? PaneController) === target, "\(dropped): the tab's view is not the new pane's in the frame that first places it")
        #expect(source.currentTabKey != key, "\(dropped): the pane the tab left still holds it")
    }

    /// The pane a tab is dropped out of keeps another tab that is ready to show. From the drop to the frame that first
    /// places the drop's new pane it shows what it showed at the drop: the dropped tab's view, and its tab row. That
    /// frame shows its other tab, and the new pane with the dropped tab. The reads between the drop and that frame in
    /// which the old pane shows something else: none.
    ///
    /// Red before: the old pane showed its other tab, and a tab row without the dropped tab, from the drop's own turn,
    /// while the new pane was not placed yet: the dropped tab's content was in no pane on screen for those frames.
    @Test(arguments: [Dropped.terminal, .chromiumPage])
    func aPaneThatKeepsAnotherTabShowsTheDroppedOneUntilTheFrameThatPlacesItsNewPane(_ dropped: Dropped) throws {
        let rig = try PaneDropRig(dropped, .edgeSplit)
        defer { rig.close() }
        let key = rig.movedKey, moved = PaneDropRig.movedTab(dropped)
        let source = try #require(rig.content.panes.values.first { $0.pane.handle == PaneDropRig.pane(1) }, "SETUP: the source pane is not mounted")
        func settle() -> Bool {
            var settling = 0
            while settling < 240, rig.step() || settling < 3 {
                rig.commit()
                settling += 1
            }
            rig.commit()
            return settling < 240
        }
        rig.store.apply(snapshot: Self.tree(after: false, stays: true, moved: moved))
        rig.content.applyCurrent()
        try #require(settle(), "SETUP: the pane's second tab did not settle")
        let staysKey = try #require(rig.store.tab(surface: Self.staysSurface)?.id, "SETUP: the store has no second tab")
        // The second tab shows once, so its content is made; then the tab to drop shows again.
        source.applySelection(StripTabID(staysKey))
        try #require(settle() && source.currentTabKey == staysKey && source.view.hostsContent, "SETUP: the source pane's second tab did not show")
        source.view.endPaintHold() // a switch still waiting for a frame that this rig never draws
        source.applySelection(StripTabID(key))
        try #require(settle() && source.currentTabKey == key && source.view.hostsContent, "SETUP: the source pane does not show the tab to drop: \(source.currentTabKey ?? "nothing")")
        source.view.endPaintHold()
        source.view.stripView.syncFromModel()
        let droppedView = try #require(source.currentContent?.view, "SETUP: the tab to drop has no view")
        let staysView = try #require(source.existingContent(for: staysKey)?.view, "SETUP: the second tab's content is not made")
        let strip = source.view.stripView
        let rowAtDrop = Set(strip.cells.keys)
        try #require(rowAtDrop == [StripTabID(key), StripTabID(staysKey)], "SETUP: the source pane's tab row does not show its two tabs: \(rowAtDrop.map(\.rawValue).sorted())")
        let screen = try #require(rig.root.screenViews.values.first { !$0.isHidden }, "SETUP: no screen shows")

        rig.store.apply(snapshot: Self.tree(after: true, stays: true, moved: moved))
        rig.content.applyCurrent()
        strip.syncFromModel() // the row hears its model, as its observation does
        let target = try #require(rig.target, "SETUP: the pane the drop makes is not mounted")
        try #require(screen.frameInput.changeIsUnshown, "SETUP: the drop's layout showed in its own turn: the new pane is placed already")
        var differs: [String] = []
        func read(_ when: String) {
            let shown = droppedView.superview === source.view.contentHost && !droppedView.isHidden && droppedView.alphaValue > 0
            if !shown { differs.append("\(when): the dropped tab's view does not show in the pane it left") }
            if staysView.superview === source.view.contentHost, !staysView.isHidden, staysView.alphaValue > 0 { differs.append("\(when): the pane's other tab shows already") }
            if Set(strip.cells.keys) != rowAtDrop { differs.append("\(when): the tab row changed to \(strip.cells.keys.map(\.rawValue).sorted())") }
        }
        read("the drop's turn")
        rig.commit()
        var frame = 0
        while screen.frameInput.changeIsUnshown, frame < 12 {
            frame += 1
            rig.step()
            strip.syncFromModel()
            if screen.frameInput.changeIsUnshown { read("frame \(frame)") }
            rig.commit()
        }
        try #require(!screen.frameInput.changeIsUnshown, "the drop's layout did not show in 12 frames")
        #expect(differs.isEmpty, "\(dropped): the old pane changed before the frame that places the new one, in \(differs.count) reads: \(differs.prefix(4))")
        // The frame that first places the new pane: both panes changed in it.
        #expect(source.currentTabKey == staysKey && staysView.superview === source.view.contentHost && !staysView.isHidden && staysView.alphaValue == 1,
                "\(dropped): frame \(frame) places the new pane and the old one does not show its other tab: it shows \(source.currentTabKey ?? "nothing")")
        #expect(source.view.paintHold.kept == nil, "\(dropped): the old pane's hold outlived the pass")
        #expect(Set(strip.cells.keys) == [StripTabID(staysKey)], "\(dropped): the old pane's tab row still shows \(strip.cells.keys.map(\.rawValue).sorted()) in the frame that places the new pane")
        #expect(target.currentTabKey == key && target.surfaceStatus.contentInstalled && droppedView.superview === target.view.contentHost && !droppedView.isHidden,
                "\(dropped): frame \(frame) first places the new pane without the dropped tab's content: it shows \(target.currentTabKey ?? "nothing")")
        #expect((rig.services.cache.presenter(of: key) as? PaneController) === target, "\(dropped): the tab's view is not the new pane's in the frame that first places it")
    }
}
