import AppKit
import CmuxNextCompat
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// What a group's lift costs. Aziz 2026-12-07, about 1,400 workspaces: "performance for dragging workspace groups in
/// current nightly is really bad ... it took a few seconds after the start of the drag gesture to get moving".
/// The lift asked the document for the drop beside every top-level block of the list, each question carrying a slot
/// for every row (the cost grew with the square of the list), and it made a row view on the card for every member
/// and another in the list for every member hidden under the card (the cost grew with the group).
/// Counts, not times: they never flake. Prints `GROUP-LIFT-COST` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarGroupDragLiftCostTests {
    static let section = "sec"

    static func doc() -> SidebarDocDrag {
        SidebarDocDrag(item: { key in
            switch key {
            case let .workspace(id): "w_\(id.rawValue)"
            case let .group(group): "g_\(group.rawValue)"
            default: nil
            }
        }, section: { _ in section }, begin: { _ in [:] }, drop: { _, _ in })
    }

    /// `count` workspaces in groups of 10, with one group of `big` members in the middle (`first`: at the top).
    static func sections(_ count: Int, big: Int = 10, first: Bool = false) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var nodes = stride(from: 0, to: count, by: 10).map { start in
            SidebarNode.group(SidebarGroup(id: GroupID("lc-g\(start)"), name: "Group \(start)", color: .green,
                                           workspaces: (start..<min(count, start + 10)).map {
                                               SidebarWorkspace(id: WorkspaceID("lc-\($0)"), title: "workspace \($0)")
                                           }))
        }
        nodes.insert(.group(SidebarGroup(id: GroupID("lc-big"), name: "Big", color: .purple, workspaces: (0..<big).map {
            SidebarWorkspace(id: WorkspaceID("lc-big-\($0)"), title: "member \($0)")
        })), at: first ? 0 : nodes.count / 2)
        return [SidebarSection(kind: .machine(machine), nodes: nodes)]
    }

    /// The op of the `row_chip` rule as the byte meter names it (`RowContentFFI.call`). A layout asks it once for each
    /// state name it lays out, eight at most (`SidebarLayoutOptions.rowChips`); with the environment's
    /// `CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO=0`, once for each workspace row. A group's lift lays the list out once without
    /// the group. That is the layout's cost, not a question of the lift's own, so it is counted apart here.
    /// `lift-base-splice` takes that layout away; the first test's bound goes back to every op then.
    static let rowContentOp = "sidebar.sidebar_row_content"

    /// `reading` without the row content op: the lift's own questions.
    static func own(_ reading: BridgeByteMeter.Reading) -> BridgeByteMeter.Reading {
        var own = reading
        own.ops[rowContentOp] = nil
        return own
    }

    static func measure(_ body: () -> Void) -> BridgeByteMeter.Reading {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        return meter.reading
    }

    /// A list of `count` workspaces under a group of `big` members, hosted as the app hosts it: the document of a scroll
    /// view 600 pt tall, so it holds views for the rows that window shows (the group fills it) and for no others.
    ///
    /// A list put straight into a plain view is as tall as its rows and makes a view for every one of them
    /// (`SidebarListView.realizationRect` falls back to the list's bounds). At 1,000 workspaces, with a drag's card in
    /// the window, that window's first layout pass did not end and took hundreds of GB. So the row views are counted
    /// here: when the list holds more than the window and its overscan show, the issue is recorded and an empty list
    /// comes back, on which a test's first `#require` of a row ends it.
    static func list(_ count: Int = 300, big: Int) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let model = SidebarModel(sections: sections(count, big: big, first: true), activeWorkspaceID: nil)
        model.docDrag = doc()
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
        scroll.drawsBackground = false
        window.contentView = scroll
        scroll.tile()
        list.frame = NSRect(origin: .zero, size: scroll.contentSize)
        scroll.documentView = list
        window.orderFrontRegardless()
        list.reload(animated: false)
        let clip = scroll.contentView.bounds
        let (top, bottom) = (clip.minY - SidebarStyle.overscan, clip.maxY + SidebarStyle.overscan)
        let shown = list.displayed.rows.filter { $0.maxY >= top && $0.y <= bottom }.count
        let held = list.rowViews.count, listed = list.displayed.rows.count
        if clip.height > 0, held <= shown { return (list, window) }
        Issue.record("the list holds \(held) row views: its window, \(clip.height) pt tall, shows \(shown) of its \(listed) rows")
        scroll.documentView = nil
        return (SidebarListView(model: SidebarModel(sections: [], activeWorkspaceID: nil)), window)
    }

    /// The reducer calls and bytes of the big group's lift and 30 pointer moves in the list (`beginDrag`, `updateDrag`).
    static func lift(_ count: Int) throws -> BridgeByteMeter.Reading {
        let (list, window) = list(count, big: 10)
        defer { window.close() }
        let header = try #require(list.displayed.row(for: .group(GroupID("lc-big"))))
        let start = NSPoint(x: 80, y: header.y + header.height / 2)
        let press = SidebarPress(key: header.key, point: start)
        list.press = press
        let reading = measure {
            list.beginDrag(press)
            for step in 1...30 { list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y + 3 * CGFloat(step)), to: nil)) }
        }
        #expect(list.drag?.group != nil, "the group lifted")
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        return reading
    }

    @Test func aGroupsLiftInTheListAsksTheReducerNoMoreInALongerList() throws {
        _ = try Self.lift(100) // the reducer's first call
        let small = try Self.lift(200), large = try Self.lift(1000)
        for (rows, reading) in [(200, small), (1000, large)] {
            for (op, cost) in reading.ops.sorted(by: { $0.value.sent > $1.value.sent }) {
                print("GROUP-LIFT-COST list rows=\(rows) \(op) calls=\(cost.calls) sent=\(cost.sent) received=\(cost.received)")
            }
        }
        // The lift's own questions (its slots, its geometry, the list's rules, the card's material): no more in a
        // longer list.
        let few = Self.own(small), many = Self.own(large)
        print("GROUP-LIFT-COST the lift's own ops: calls=\(few.calls) sent=\(few.sent) at 200 rows, calls=\(many.calls) sent=\(many.sent) at 1,000")
        #expect(few.calls > 0, "the drag asks the reducer")
        #expect(many.calls <= few.calls + 4, "calls: \(many.calls) at 1,000 rows, \(few.calls) at 200")
        // The same blocks near the card at both sizes; a longer list's numbers have more digits.
        #expect(many.sent <= few.sent * 3 / 2 + 4096, "bytes sent: \(many.sent) at 1,000 rows, \(few.sent) at 200")
        // The row chip's question, counted apart (`rowContentOp`): at most eight for the one layout the lift makes
        // (one per state name), or one for each workspace outside the group with the memo off. A second layout at
        // the lift would double it.
        let chipsFew = small.ops[Self.rowContentOp]?.calls ?? 0, chipsMany = large.ops[Self.rowContentOp]?.calls ?? 0
        print("GROUP-LIFT-COST row content calls: \(chipsFew) at 200 rows, \(chipsMany) at 1,000")
        let memo = SidebarLayoutOptions.memoizesRowChips
        #expect(chipsFew <= (memo ? 8 : 200), "row content calls at 200 rows: \(chipsFew)")
        #expect(chipsMany <= (memo ? 8 : 1000), "row content calls at 1,000 rows: \(chipsMany)")
    }

    /// The row views a lift of the big group configures: the rows on the card and any the list makes under it.
    static func configuresAtLift(big: Int) throws -> Int {
        let (list, window) = list(big: big)
        defer { window.close() }
        let shown = try #require(list.displayed.row(for: .group(GroupID("lc-big"))))
        list.press = SidebarPress(key: shown.key, point: NSPoint(x: 80, y: shown.y + shown.height / 2))
        let before = SidebarPerfCounters.count(.rowConfigures)
        list.beginDrag(try #require(list.press))
        let made = SidebarPerfCounters.count(.rowConfigures) - before
        #expect(list.drag?.group != nil, "the group lifted")
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        return made
    }

    @Test func aLiftDrawsTheRowsTheWindowShowsNotTheGroupsMembers() throws {
        let few = try Self.configuresAtLift(big: 40), many = try Self.configuresAtLift(big: 400)
        print("GROUP-LIFT-COST row views configured at lift: \(few) for 40 members, \(many) for 400")
        // A 600 pt window shows about 21 rows; the card draws those, a few past the window's edge and its own four.
        #expect(many <= 60, "a lift of 400 members configured \(many) row views")
        #expect(many <= few + 4, "400 members: \(many) row views, 40 members: \(few)")
    }
}
