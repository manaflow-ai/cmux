import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The row views an open group's lift takes, and the ones the list makes for it after. User 2026-12-08: "btw
/// workpacse group drags feel faster but coudl still use a lto more imporvement, also an open wrokpascse group
/// (Espeically a large one) takes considerably logner fo rintial darg movement". On a built app an open group of 20
/// made 18 row views in its lift's turn and a closed one made one: the card drew a view of its own for every row of
/// the group the window showed, while the list kept its own views of those rows hidden under it. And one scroll under
/// a held open group of 100 made a view for every member (78 configured in its turn), as a change of the model
/// under it did: every row of a lifted group stands in the card's gap.
/// The card now carries the list's own views of the rows its cut shows; the list gets new ones a frame at a time
/// while the drag is held, and a row under the card that has no view gets none until the drop.
/// Counts and identities, not times: they never flake. Prints `GROUP-LIFT-VIEWS` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarGroupLiftRowViewsTests {
    static let group = GroupID("lv-big")

    /// The work the list schedules for after a frame's commit (`SidebarListView.afterFrameCommit`), run by the test
    /// one frame at a time.
    @MainActor final class Frames {
        var waiting: [@MainActor () -> Void] = []

        /// Runs what waited when the frame began (what that schedules waits for the next one); false with nothing to run.
        func next() -> Bool {
            let work = waiting
            waiting = []
            for run in work { run() }
            return !work.isEmpty
        }
    }

    @MainActor struct Harness {
        let sidebar: SidebarView
        let window: NSWindow
        let frames: Frames
        let members: [SidebarRowKey]
        var list: SidebarListView { sidebar.list }

        /// The group's member rows that have a view of the list's own now.
        var shown: [SidebarRowKey] { members.filter { list.rowViews[$0] != nil } }
    }

    /// A sidebar 900 pt tall whose list holds a loose workspace and, under it, one open group of `members`
    /// workspaces: nothing stands under the group, so its lift brings no other row into the window, and the row
    /// above it keeps the section from standing empty without the group (an empty section draws a row of its own).
    static func make(members count: Int) -> Harness {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ids = (0..<count).map { WorkspaceID("lv-\($0)") }
        let big = SidebarGroup(id: group, name: "Big", color: .purple,
                               workspaces: ids.enumerated().map { SidebarWorkspace(id: $0.element, title: "member \($0.offset)") })
        let loose = SidebarWorkspace(id: WorkspaceID("lv-loose"), title: "loose")
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [.workspace(loose), .group(big)])],
                                 activeWorkspaceID: loose.id)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let frames = Frames()
        sidebar.list.afterFrameCommit = { frames.waiting.append($0) }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 900))
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        return Harness(sidebar: sidebar, window: window, frames: frames, members: ids.map(SidebarRowKey.workspace))
    }

    /// Lifts the group by its header, as the pointer's first move past the drag threshold does.
    static func lift(_ h: Harness) throws -> SidebarListDrag {
        let header = try #require(h.list.displayed.row(for: .group(group)))
        let press = SidebarPress(key: header.key, point: NSPoint(x: 80, y: header.y + header.height / 2))
        h.list.press = press
        h.list.beginDrag(press)
        let drag = try #require(h.list.drag, "the group did not lift")
        try #require(drag.group != nil, "the lift is not a group's")
        return drag
    }

    /// Ends the drag as Escape does and lets its card land.
    static func end(_ h: Harness) {
        h.list.cancelDrag()
        if let landing = h.list.landing { h.list.finishLand(landing, then: nil) }
    }

    @Test(arguments: [40, 400])
    func anOpenGroupsLiftMakesAndConfiguresNoRowView(members: Int) throws {
        let h = Self.make(members: members)
        defer { h.window.close() }
        let shown = h.shown.count
        try #require(shown >= 10, "the list shows only \(shown) of the group's rows")
        let made = SidebarPerfCounters.count(.rowViewsMade), configured = SidebarPerfCounters.count(.rowConfigures)
        let drag = try Self.lift(h)
        defer { Self.end(h) }
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        let nowConfigured = SidebarPerfCounters.count(.rowConfigures) - configured
        let carried = drag.liftBlock?.owed.count ?? 0
        print("GROUP-LIFT-VIEWS members=\(members) shown=\(shown) carried=\(carried) made=\(nowMade) configured=\(nowConfigured)")
        #expect(nowMade == 0, "the lift of an open group of \(members) made \(nowMade) row views")
        #expect(nowConfigured == 0, "the lift of an open group of \(members) configured \(nowConfigured) row views")
        #expect(carried >= 2 && carried <= SidebarListLift.cardRows,
                "the card carries \(carried) of the list's own row views, its cut shows \(SidebarListLift.cardRows) rows")
    }

    @Test func theCardCarriesTheListsOwnViewOfARow() throws {
        let h = Self.make(members: 40)
        defer { h.window.close() }
        let member = h.members[2]
        let own = try #require(h.list.rowViews[member], "the list shows no view for the group's third member")
        let header = try #require(h.list.rowViews[.group(Self.group)], "the list shows no view for the group's header")
        let drag = try Self.lift(h)
        defer { Self.end(h) }
        #expect(own.isDescendant(of: drag.lift), "the member's own view is not on the card")
        #expect(header.isDescendant(of: drag.lift), "the header's own view is not on the card")
        #expect(own.alphaValue == 1 && !own.isHidden, "the member's view on the card does not show (alpha \(own.alphaValue))")
        #expect(h.list.rowViews[member] == nil, "the list still counts the view the card carries as its own")
        #expect(h.list.suppressed.contains(member), "the member is not hidden in the list")
    }

    @Test func theListGetsItsViewsBackOneACommittedFrame() throws {
        let h = Self.make(members: 400)
        defer { h.window.close() }
        let drag = try Self.lift(h)
        defer { Self.end(h) }
        let owed = try #require(drag.liftBlock?.owed)
        try #require(owed.count >= 2, "the card took only \(owed.count) of the list's views")
        #expect(owed.allSatisfy { h.list.rowViews[$0] == nil }, "a row whose view the card carries has another in the lift's turn")
        var frames = 0
        while frames < 200 {
            let had = owed.filter { h.list.rowViews[$0] != nil }.count
            let made = SidebarPerfCounters.count(.rowViewsMade)
            guard h.frames.next() else { break }
            frames += 1
            let got = owed.filter { h.list.rowViews[$0] != nil }.count - had
            #expect(got <= 1, "frame \(frames) gave \(got) rows a view")
            #expect(SidebarPerfCounters.count(.rowViewsMade) - made <= 1, "frame \(frames) made \(SidebarPerfCounters.count(.rowViewsMade) - made) row views")
        }
        print("GROUP-LIFT-VIEWS refill: \(owed.count) rows in \(frames) frames")
        #expect(frames >= owed.count, "\(owed.count) rows got their views in \(frames) frames")
        for key in owed {
            let view = try #require(h.list.rowViews[key], "\(key) has no view of the list's own after the refill")
            #expect(view.superview === h.list && !view.isDescendant(of: drag.lift), "\(key)'s new view is not in the list")
            #expect(view.alphaValue == 0, "\(key)'s new view shows under the card (alpha \(view.alphaValue))")
        }
    }

    /// A cancel before the list got its views back, and one after: every row of the group the list shows is drawn by
    /// a view of the list's own again, whole.
    @Test(arguments: [false, true])
    func aCancelledLiftLeavesEveryRowDrawnInTheList(refilled: Bool) throws {
        let h = Self.make(members: 40)
        defer { h.window.close() }
        let before = h.shown
        try #require(before.count >= 10, "the list shows only \(before.count) of the group's rows")
        let drag = try Self.lift(h)
        var frames = 0
        while refilled, frames < 200, h.frames.next() { frames += 1 }
        Self.end(h)
        #expect(h.list.drag == nil && h.list.landing == nil, "the drag did not end")
        #expect(h.list.suppressed.isEmpty, "rows stay hidden: \(h.list.suppressed)")
        #expect(drag.lift.superview == nil, "the card is still in the list")
        for key in before + [.group(Self.group)] {
            let view = try #require(h.list.rowViews[key], "\(key) has no view after the cancel (refilled \(refilled))")
            #expect(view.superview === h.list && !view.isHidden && view.alphaValue == 1,
                    "\(key) does not show after the cancel (refilled \(refilled), alpha \(view.alphaValue))")
        }
    }

    @Test func aScrollUnderAHeldGroupMakesNoViewForItsRows() throws {
        let h = Self.make(members: 400)
        defer { h.window.close() }
        _ = try Self.lift(h)
        defer { Self.end(h) }
        let made = SidebarPerfCounters.count(.rowViewsMade), configured = SidebarPerfCounters.count(.rowConfigures)
        let views = h.shown.count
        h.list.realizeVisibleRows()
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        let nowConfigured = SidebarPerfCounters.count(.rowConfigures) - configured
        print("GROUP-LIFT-VIEWS a scroll under a held group of 400: made=\(nowMade) configured=\(nowConfigured)")
        #expect(nowMade == 0, "a scroll under a held group of 400 made \(nowMade) row views")
        #expect(nowConfigured == 0, "a scroll under a held group of 400 configured \(nowConfigured) row views")
        #expect(h.shown.count == views, "a scroll under a held group gave \(h.shown.count - views) of its rows a view")
    }

    /// The model changes under a held drag (an agent's status, a new workspace): the list lays the drag's look out
    /// again, and the rows under the card that have no view still get none.
    @Test func aReloadUnderAHeldGroupMakesNoViewForItsRows() throws {
        let h = Self.make(members: 400)
        defer { h.window.close() }
        _ = try Self.lift(h)
        defer { Self.end(h) }
        let made = SidebarPerfCounters.count(.rowViewsMade)
        let views = h.shown.count
        h.list.reload(animated: false, fromModel: true)
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        print("GROUP-LIFT-VIEWS a reload under a held group of 400: made=\(nowMade)")
        #expect(h.list.drag != nil, "the reload ended the drag")
        #expect(nowMade == 0, "a reload under a held group of 400 made \(nowMade) row views")
        #expect(h.shown.count == views, "a reload under a held group gave \(h.shown.count - views) of its rows a view")
    }
}
