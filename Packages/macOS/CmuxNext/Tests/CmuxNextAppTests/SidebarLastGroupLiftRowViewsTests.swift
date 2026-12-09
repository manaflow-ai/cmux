import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The row views made when the LAST open group of a long list is lifted while the list is scrolled to it. User,
/// 2026-12-08: "an open wrokpascse group (Espeically a large one) takes considerably logner fo rintial darg movement".
/// On a built app the lift of an open group of 500 that ends a list of 1,977 rows made 456 row views in the lift's
/// turn and missed 75 of the 80 frames the card was then held for; an open group of 1,000 near the top of the same
/// list made 23. Lifted, a group's rows leave the document: when the group ends the list, the document then ends
/// above the window's bottom edge and the scroll view moves the list down to its new end, a scroll in the lift's own
/// turn. Every row of the lifted group stands in the card's gap, so that scroll found each of them "in view" and
/// made a view for every member that had none: the cost grew with the group.
/// A row under the card gets no view until the drop (`ridesUnderCard`), so the lift costs the rows the scroll brings
/// in from above, at most a window of them, whatever the group holds.
/// Counts, not times: they never flake. Prints `LAST-GROUP-LIFT-VIEWS` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarLastGroupLiftRowViewsTests {
    static let group = GroupID("lg-big")

    @MainActor struct Harness {
        let sidebar: SidebarView
        let window: NSWindow
        let members: [SidebarRowKey]
        var list: SidebarListView { sidebar.list }

        /// How many of the group's member rows have a view of the list's own now.
        var shown: Int { members.filter { list.rowViews[$0] != nil }.count }
    }

    /// A sidebar 900 pt tall whose list holds `above` loose workspaces and, after them, one open group of `members`
    /// workspaces: the group ends the list.
    static func make(above: Int, members count: Int) -> Harness {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let loose = (0..<above).map { SidebarWorkspace(id: WorkspaceID("lg-loose-\($0)"), title: "loose \($0)") }
        let ids = (0..<count).map { WorkspaceID("lg-\($0)") }
        let big = SidebarGroup(id: group, name: "Big", color: .purple,
                               workspaces: ids.enumerated().map { SidebarWorkspace(id: $0.element, title: "member \($0.offset)") })
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: loose.map(SidebarNode.workspace) + [.group(big)])],
                                 activeWorkspaceID: loose.first?.id)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        // The views the list owes the card's rows come a frame at a time: no frame runs here.
        sidebar.list.afterFrameCommit = { _ in }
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
        return Harness(sidebar: sidebar, window: window, members: ids.map(SidebarRowKey.workspace))
    }

    @Test(arguments: [100, 500, 1000])
    func theLiftOfTheLastOpenGroupMakesNoViewPerMember(members: Int) throws {
        let h = Self.make(above: 300, members: members)
        defer { h.window.close() }
        let scroll = try #require(h.list.enclosingScrollView, "the list stands in no scroll view")
        let clip = scroll.contentView
        // The list scrolled to the group: its header 200 pt under the window's top edge, its rows to the bottom edge.
        let header = try #require(h.list.displayed.row(for: .group(Self.group)), "the list draws no header for the group")
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: header.y - 200))
        scroll.reflectScrolledClipView(clip)
        h.list.realizeVisibleRows()
        let scrolledTo = clip.bounds.minY
        try #require(scrolledTo > 900, "the list did not scroll to the group (at \(scrolledTo))")
        let shown = h.shown
        try #require(shown >= 10, "the list shows only \(shown) of the group's rows")
        // The rows one place of the window can hold a view for (its height and the rows kept ready past both edges).
        let page = Int((h.list.realizationRect().height / h.list.metrics.rowHeight).rounded(.up))
        try #require(page >= 20 && page < members, "a window of \(page) rows cannot tell a page from the group of \(members)")

        let made = SidebarPerfCounters.count(.rowViewsMade), configured = SidebarPerfCounters.count(.rowConfigures)
        let press = SidebarPress(key: header.key, point: NSPoint(x: 80, y: header.y + header.height / 2))
        h.list.press = press
        h.list.beginDrag(press)
        let drag = try #require(h.list.drag, "the group did not lift")
        defer {
            h.list.cancelDrag()
            if let landing = h.list.landing { h.list.finishLand(landing, then: nil) }
        }
        try #require(drag.group != nil, "the lift is not a group's")
        // The document now ends above the window's bottom edge. The scroll view moves the list down to its new end
        // (on a built app in the lift's own turn); done here too, so the count does not hang on when it does.
        let movedByItself = scrolledTo - clip.bounds.minY
        let end = clip.constrainBoundsRect(clip.bounds).origin
        if end != clip.bounds.origin {
            clip.setBoundsOrigin(end)
            scroll.reflectScrolledClipView(clip)
        }
        h.list.realizeVisibleRows()
        let moved = scrolledTo - clip.bounds.minY
        try #require(moved > 100, "the lift left the list where it was (moved \(moved) pt): the group does not end the list")

        let nowMade = SidebarPerfCounters.count(.rowViewsMade) - made
        let nowConfigured = SidebarPerfCounters.count(.rowConfigures) - configured
        print("LAST-GROUP-LIFT-VIEWS members=\(members) shown=\(shown) page=\(page) moved=\(Int(moved)) by_itself=\(Int(movedByItself)) "
            + "made=\(nowMade) configured=\(nowConfigured) members_with_a_view_after=\(h.shown)")
        #expect(nowMade <= page, "the lift of the last open group of \(members) made \(nowMade) row views: more than a window holds (\(page))")
        #expect(h.shown <= shown, "the lift gave \(h.shown - shown) of the group's rows under the card a view")
    }
}
