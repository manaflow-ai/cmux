import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// What a held open group costs the list for each row it carries: nothing. User, 2026-12-08: "workpacse group drags
/// feel faster but coudl still use a lto more imporvement, also an open wrokpascse group (Espeically a large one)
/// takes considerably logner fo rintial darg movement". Every row of a lifted group stands in the card's gap, so the
/// drag's look visited each of them at the lift and at every slot the card took, and read its frame; a frame read the
/// row geometry (the inset and the indent, derived from the design's values at every read) once more for every row,
/// at the lift for the card's rows too. The lift and each look are now one pass over the rows they read
/// (`withRowGeometry`), and a look visits no hidden row that has no view (`dragLookRows`).
/// Counts, not times: they never flake. Prints `OPEN-GROUP-DRAG-PASS` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarOpenGroupDragPassTests {
    static let group = GroupID("gp-big")
    /// The slots the card takes in one drag here.
    static let slots = 3

    /// One drag of the open group: its lift, and the first `slots` slots its card takes on the way down.
    struct Reading {
        /// Reads of the row geometry (`SidebarListView.insetReads`) in the lift's turn.
        var liftReads = 0
        /// Reads of the row geometry in the pointer moves that put the card in a new slot.
        var moveReads = 0
        /// The slots the card took.
        var slotChanges = 0
        /// The most rows a look visits after one of those slots (`SidebarListView.dragLookRows`).
        var lookRows = 0
    }

    /// Lifts an open group of `count` workspaces that stands over 40 loose ones in a sidebar 900 pt tall, by its
    /// header, and moves the pointer down 5 pt at a time until the card has taken `slots` slots.
    static func drag(members count: Int) throws -> Reading {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ids = (0..<count).map { WorkspaceID("gp-\($0)") }
        let big = SidebarGroup(id: group, name: "Big", color: .purple,
                               workspaces: ids.enumerated().map { SidebarWorkspace(id: $0.element, title: "member \($0.offset)") })
        let loose = (0..<40).map { SidebarWorkspace(id: WorkspaceID("gp-loose-\($0)"), title: "loose \($0)") }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [.group(big)] + loose.map(SidebarNode.workspace))],
                                 activeWorkspaceID: loose.first?.id)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        // The views the list owes the card's rows come a frame at a time: no frame runs here.
        sidebar.list.afterFrameCommit = { _ in }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 900))
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        sidebar.layoutSubtreeIfNeeded()
        let list = sidebar.list
        list.reload(animated: false)

        let header = try #require(list.displayed.row(for: .group(group)), "the list draws no header for the group")
        // The rows one place of the window can hold a view for: the group is taller than that at both sizes.
        let page = Int((list.realizationRect().height / list.metrics.rowHeight).rounded(.up))
        try #require(page >= 20 && page < count, "a window of \(page) rows cannot tell a page from the group of \(count)")

        var reading = Reading()
        var reads = list.insetReads
        let start = NSPoint(x: 80, y: header.y + header.height / 2)
        let press = SidebarPress(key: header.key, point: start)
        list.press = press
        list.beginDrag(press)
        let drag = try #require(list.drag, "the group did not lift")
        defer {
            list.cancelDrag()
            if let landing = list.landing { list.finishLand(landing, then: nil) }
        }
        var slot = try #require(drag.group, "the lift is not a group's").slot
        reading.liftReads = list.insetReads - reads
        for step in 1...120 where reading.slotChanges < slots {
            reads = list.insetReads
            list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y + 5 * CGFloat(step)), to: nil))
            guard let now = drag.group?.slot, now != slot else { continue }
            slot = now
            reading.slotChanges += 1
            reading.moveReads += list.insetReads - reads
            reading.lookRows = max(reading.lookRows, list.dragLookRows(list.displayed, realize: list.realizationRect()).count)
        }
        return reading
    }

    @Test func aHeldOpenGroupCostsTheSameAtAThousandMembersAsAtAHundred() throws {
        let small = try Self.drag(members: 100), large = try Self.drag(members: 1000)
        for (members, r) in [(100, small), (1000, large)] {
            print("OPEN-GROUP-DRAG-PASS members=\(members) lift_geometry_reads=\(r.liftReads) slot_changes=\(r.slotChanges) "
                + "move_geometry_reads=\(r.moveReads) look_rows=\(r.lookRows)")
        }
        try #require(small.slotChanges == Self.slots && large.slotChanges == Self.slots,
                     "the card took \(small.slotChanges) and \(large.slotChanges) slots, not \(Self.slots) each")
        #expect(large.liftReads <= small.liftReads + 2,
                "the lift read the row geometry \(large.liftReads) times at 1,000 members, \(small.liftReads) at 100")
        #expect(large.moveReads <= small.moveReads + 2,
                "\(Self.slots) slot changes read the row geometry \(large.moveReads) times at 1,000 members, \(small.moveReads) at 100")
        #expect(large.lookRows <= small.lookRows + 2,
                "a look after a slot change visits \(large.lookRows) rows at 1,000 members, \(small.lookRows) at 100")
    }
}
