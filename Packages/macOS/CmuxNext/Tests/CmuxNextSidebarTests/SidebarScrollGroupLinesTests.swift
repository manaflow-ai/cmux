import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A scroll down a group taller than the window makes that group's line once. The lines are made near the visible
/// rows and made again when the scroll passes what the last pass covered; that cover was the window the pass was
/// asked for, so down one tall group every window height made the same line again, reading every row of the group
/// (85 of 369 samples in the wheel events of a flick down 1,500 workspaces in a few groups, 2026-12-07). A pass's
/// lines are whole for every group among its rows, so the cover is those rows too
/// (`SidebarListView.groupLines`).
@MainActor @Suite struct SidebarScrollGroupLinesTests {
    private typealias Harness = SidebarRowGeometryTests.Harness
    static let tall = GroupID("lines-tall")

    /// A group of three, a group of `count`, a group of three, then forty loose rows, in a sidebar 900 pt tall.
    private static func make(_ count: Int = 400, extra: [SidebarNode] = []) -> (Harness, SidebarModel, [SidebarNode]) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ws = { (name: String) in SidebarWorkspace(id: WorkspaceID(name), title: name) }
        let group = { (id: String, names: [String]) in
            SidebarNode.group(SidebarGroup(id: GroupID(id), name: id, color: .green, workspaces: names.map(ws)))
        }
        let nodes: [SidebarNode] = [group("lines-first", (0..<3).map { "first-\($0)" }), group(tall.rawValue, (0..<count).map { "tall-\($0)" }),
                                    group("lines-last", (0..<3).map { "last-\($0)" })] + (0..<40).map { SidebarNode.workspace(ws("loose-\($0)")) }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes + extra)], activeWorkspaceID: nil)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        return (Harness(sidebar: sidebar, window: window), model, nodes)
    }

    private func move(_ h: Harness, to y: CGFloat) {
        let clip = h.sidebar.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        h.sidebar.scrollView.reflectScrolledClipView(clip)
    }

    /// Rows the line passes of `body` read. Synchronous on the main actor, so no other test's passes land in it.
    private func lineRows(_ body: () -> Void) -> Int {
        let before = SidebarPerfCounters.count(.groupLineRows)
        body()
        return SidebarPerfCounters.count(.groupLineRows) - before
    }

    /// Every group's rail from a pass over all the rows, by group.
    private func everyRail(_ list: SidebarListView) -> [GroupID: CGRect] {
        let lines = SidebarGroupLine.lines(list.displayed.rows, colors: list.lineColors, nested: !list.legacyNestedRails,
                                           style: list.model.groupHeaderDetails.background) { list.frame(for: $0) }
        return Dictionary(lines.map { ($0.group, $0.frame) }, uniquingKeysWith: { first, _ in first })
    }

    /// Every group the realization rect reaches shows its rail, and it is the rail a pass over every row makes.
    private func check(_ list: SidebarListView, _ every: [GroupID: CGRect], _ when: String) {
        let realize = list.realizationRect(), shown = list.groupLineViews.shown
        let inView = Set(list.displayed.rows.filter { $0.maxY > realize.minY && $0.y < realize.maxY }.compactMap(\.group))
        for group in inView {
            #expect(shown[group]?.frame == every[group], "\(when): group \(group.rawValue) shows \(String(describing: shown[group])), a full pass makes \(String(describing: every[group]))")
        }
    }

    @Test func aScrollDownOneTallGroupReadsItsRowsForItsLineOnce() throws {
        let (h, _, _) = Self.make()
        defer { h.window.close() }
        let list = h.list, every = everyRail(list)
        let top = try #require(list.displayed.row(for: .group(Self.tall))?.maxY)
        move(h, to: top + 300) // inside the tall group: its line is made here at the latest
        check(list, every, "inside the tall group")
        var worst = ""
        let read = lineRows {
            for step in 1...160 { // 4,800 pt, five window heights, all of it over the tall group's rows
                move(h, to: top + 300 + CGFloat(step) * 30)
                if list.groupLineViews.shown[Self.tall]?.frame != every[Self.tall], worst.isEmpty { worst = "step \(step)" }
            }
        }
        print("SIDEBAR-SCROLL-GROUP-LINES rows read for the lines over 4,800 pt down one group of 400: \(read)")
        #expect(read == 0, "a scroll that stayed over one group read \(read) rows to make its line again")
        #expect(worst.isEmpty, "the tall group's rail was not the full pass's at \(worst)")
        check(list, every, "after 4,800 pt")
    }

    /// The lines a scroll reaches are still made when it reaches them: from the top to the end and back, every group
    /// with a row near the viewport shows the rail a pass over every row makes, at every tick.
    @Test func everyGroupAScrollReachesShowsItsFullRail() throws {
        let (h, _, _) = Self.make(120)
        defer { h.window.close() }
        let list = h.list, every = everyRail(list)
        let end = max(0, list.frame.height - 900)
        try #require(end > 3_000, "the list is only \(list.frame.height) pt tall")
        check(list, every, "at rest")
        var y: CGFloat = 0
        while y < end {
            y = min(end, y + 90)
            move(h, to: y)
            check(list, every, "down at \(y)")
        }
        while y > 0 {
            y = max(0, y - 150)
            move(h, to: y)
            check(list, every, "up at \(y)")
        }
    }

    /// A change of the rows makes the lines and their cover again: a group added below the tall one while the list is
    /// scrolled inside it shows its rail when the scroll reaches it.
    @Test func aGroupAddedWhileScrolledShowsItsRailWhenReached() throws {
        let (h, model, nodes) = Self.make(120)
        defer { h.window.close() }
        let list = h.list
        let top = try #require(list.displayed.row(for: .group(Self.tall))?.maxY)
        move(h, to: top + 600)
        let added = GroupID("lines-added")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let group = SidebarNode.group(SidebarGroup(id: added, name: "added", color: .green, workspaces: (0..<4).map {
            SidebarWorkspace(id: WorkspaceID("added-\($0)"), title: "added-\($0)")
        }))
        model.setSections([SidebarSection(kind: .machine(machine), nodes: Array(nodes[..<3]) + [group] + Array(nodes[3...]))])
        h.sidebar.renderNow()
        h.sidebar.layoutSubtreeIfNeeded()
        let header = try #require(list.displayed.row(for: .group(added)), "the added group has no header row")
        let every = everyRail(list)
        try #require(every[added] != nil, "a full pass makes no rail for the added group")
        var y = top + 600
        while y < header.y - 200 {
            y += 120
            move(h, to: y)
            check(list, every, "towards the added group at \(y)")
        }
        #expect(list.groupLineViews.shown[added]?.frame == every[added], "the added group shows \(String(describing: list.groupLineViews.shown[added]))")
    }
}
