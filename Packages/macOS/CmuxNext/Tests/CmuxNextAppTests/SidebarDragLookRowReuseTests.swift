import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The row views a drag's look takes for the rows it brings into the window. User 2026-12-08: "btw workpacse group
/// drags feel faster but coudl still use a lto more imporvement, also an open wrokpascse group (Espeically a large
/// one) takes considerably logner fo rintial darg movement". A lifted group's card is cut to its header and three
/// rows, so the rows under a tall group come into the window in the lift's turn. Each took its own parked view or a
/// spare, else a new one: the views parked for other rows (rows that left the window: a fold, an earlier drag, a
/// space left) waited unused while the lift made new ones, every time another group
/// was lifted. A row the look brings in now takes a view the list already holds, as a row a scroll brings in does:
/// at a group's lift the view of a lifted row the card does not show (`SidebarLiftRowsThereTests`), else a parked
/// view of its kind.
/// Counts and identities, not times: they never flake. Prints `DRAG-LOOK-REUSE` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarDragLookRowReuseTests {
    static let group = GroupID("lr-big")

    /// A sidebar 600 pt tall: one open group of `members` workspaces, then `under` loose workspaces. The group fills
    /// the window and more, so none of the rows under it has a view until the group lifts.
    static func make(members: Int, under: Int) -> (sidebar: SidebarView, window: NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let big = SidebarGroup(id: group, name: "Big", color: .purple,
                               workspaces: (0..<members).map { SidebarWorkspace(id: WorkspaceID("lr-\($0)"), title: "member \($0)") })
        let loose = (0..<under).map { SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("lr-under-\($0)"), title: "under \($0)")) }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [SidebarNode.group(big)] + loose)],
                                 activeWorkspaceID: nil)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        // No spare is made between the test's steps: what waits for a committed frame waits.
        sidebar.list.afterFrameCommit = { _ in }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        return (sidebar, window)
    }

    /// Parks `count` workspace row views of rows the list does not hold, as the views of rows that left the window
    /// wait (`SidebarListView.recycle`): hidden in the list.
    static func park(_ count: Int, in list: SidebarListView) -> [SidebarRowView] {
        (0..<count).map { index -> SidebarRowView in
            let view = WorkspaceRowView(key: .workspace(WorkspaceID("lr-parked-\(index)")))
            list.addSubview(view, positioned: .above, relativeTo: list.decorations)
            list.recycle(view)
            return view
        }
    }

    /// Lifts the group by its header, as the pointer's first move past the drag threshold does.
    static func lift(_ list: SidebarListView) throws {
        let header = try #require(list.displayed.row(for: .group(group)))
        let press = SidebarPress(key: header.key, point: NSPoint(x: 80, y: header.y + header.height / 2))
        list.press = press
        list.beginDrag(press)
        try #require(list.drag?.group != nil, "the group did not lift")
    }

    /// Ends the drag as Escape does and lets its card land.
    static func end(_ list: SidebarListView) {
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
    }

    /// The rows of the look the list's window reaches that the card does not carry.
    static func reached(_ list: SidebarListView) -> [SidebarRow] {
        let realize = list.realizationRect()
        return list.displayed.rows.filter { !list.suppressed.contains($0.key) && list.drawnFrame(for: $0).intersects(realize) }
    }

    @Test func aLiftTakesTheViewsThatWaitForTheRowsItBringsIn() throws {
        let (sidebar, window) = Self.make(members: 40, under: 80)
        defer { window.close() }
        let list = sidebar.list
        let parked = Self.park(list.rowPool.limit, in: list)
        let before = Set(list.rowViews.keys)
        // Every row view the list holds before the lift, shown or parked: a view that is not one of them was made
        // in the lift's turn.
        let held = Set(list.subviews.compactMap { $0 as? SidebarRowView }.map(ObjectIdentifier.init))
        let made = SidebarPerfCounters.count(.rowViewsMade)
        try Self.lift(list)
        defer { Self.end(list) }
        // The card's own views count here too (none since it carries the list's): the rows that came in are told
        // apart by the view each one is drawn by.
        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        let rows = Self.reached(list)
        let entered = rows.filter { !before.contains($0.key) }
        let taken = entered.filter { row in list.rowViews[row.key].map { held.contains(ObjectIdentifier($0)) } ?? false }
        print("DRAG-LOOK-REUSE parked=\(parked.count) entered=\(entered.count) took a view the list held=\(taken.count) made in the turn=\(nowMade)")
        try #require(entered.count >= 8, "the lift brought only \(entered.count) rows into the window")
        try #require(entered.count <= parked.count, "\(entered.count) rows came in, \(parked.count) views waited")
        #expect(taken.count == entered.count,
                "\(entered.count - taken.count) of the \(entered.count) rows that came in are drawn by a view made for them, with \(parked.count) waiting")
        for row in rows where list.rowViews[row.key] == nil {
            Issue.record("\(row.key) is in the window and has no view")
        }
    }

    /// A view that drew or waited for another row shows the row it took: its key, whole, in the list, at the row's slot.
    @Test func aViewItTakesShowsItsNewRowInPlace() throws {
        let (sidebar, window) = Self.make(members: 40, under: 80)
        defer { window.close() }
        let list = sidebar.list
        _ = Self.park(list.rowPool.limit, in: list)
        let before = Set(list.rowViews.keys)
        let held = Set(list.subviews.compactMap { $0 as? SidebarRowView }.map(ObjectIdentifier.init))
        try Self.lift(list)
        defer { Self.end(list) }
        let entered = Self.reached(list).filter { !before.contains($0.key) }
        try #require(entered.count >= 8, "the lift brought only \(entered.count) rows into the window")
        var rebound = 0
        for row in entered {
            let view = try #require(list.rowViews[row.key], "\(row.key) has no view")
            if held.contains(ObjectIdentifier(view)) { rebound += 1 }
            #expect(view.key == row.key, "\(row.key) is drawn by the view of \(view.key)")
            #expect(view.superview === list && !view.isHidden, "\(row.key)'s view does not show in the list")
            #expect(view.frame == list.drawnFrame(for: row), "\(row.key)'s view is at \(view.frame), its slot is \(list.drawnFrame(for: row))")
        }
        #expect(rebound >= 5, "only \(rebound) of \(entered.count) rows took a view the list held for another row")
    }

    /// With no view waiting the look is the same: every row it brings in is drawn, in a spare or a new view.
    @Test func withNoViewWaitingALiftStillDrawsEveryRowItBringsIn() throws {
        let (sidebar, window) = Self.make(members: 40, under: 80)
        defer { window.close() }
        let list = sidebar.list
        let before = Set(list.rowViews.keys)
        try Self.lift(list)
        defer { Self.end(list) }
        let rows = Self.reached(list)
        try #require(rows.filter { !before.contains($0.key) }.count >= 8, "the lift brought few rows into the window")
        for row in rows {
            let view = try #require(list.rowViews[row.key], "\(row.key) is in the window and has no view")
            #expect(view.key == row.key && view.superview === list && !view.isHidden, "\(row.key)'s view does not show in the list")
        }
    }
}
