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

    static func measure(_ body: () -> Void) -> BridgeByteMeter.Reading {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        return meter.reading
    }

    /// The reducer calls and bytes of one group's lift and 60 pointer moves over a list of `count` workspaces: the
    /// slots as the list makes them (`SidebarListView.groupDrag`), each drop asked of the document's geometry.
    static func drag(_ count: Int) -> BridgeByteMeter.Reading {
        let base = SidebarLayout.make(sections: sections(count), metrics: .standard, options: SidebarLayoutOptions())
        let doc = doc()
        let top = base.row(for: .group(GroupID("lc-big")))?.y ?? 0
        return measure {
            let geometry = doc.geometry(base, width: 240, acceptance: [:])
            let slots = SidebarGroupDragSlots(base: base, groupTop: top, card: 120, lead: 6, trail: 4, carried: []) { block, after in
                let key: String? = switch block.head.key {
                case .section, .emptySection: after ? doc.section(block.head.section) : nil
                default: doc.item(block.head.key)
                }
                guard let key, let target = geometry.beside(row: block.row, key: key, after: after)?.target else { return nil }
                return SidebarGroupDrag.Drop(position: DropPosition(section: block.head.section, index: block.nextIndex), doc: target)
            }
            for step in 0..<60 { _ = slots.layout(slot: slots.slot(cardCentre: top + 60 + 3 * CGFloat(step))) }
        }
    }

    @Test func aLiftAndItsMovesAskTheReducerNoMoreInALongerList() {
        _ = Self.drag(100) // the reducer's first call
        let small = Self.drag(200), large = Self.drag(4000)
        print("GROUP-LIFT-COST rows=200 \(small.summary)")
        print("GROUP-LIFT-COST rows=4000 \(large.summary)")
        #expect(small.calls > 0, "the drag asks the reducer")
        #expect(large.calls <= small.calls + 4, "calls: \(large.calls) at 4,000 rows, \(small.calls) at 200")
        // The same blocks near the card at both sizes; a longer list's numbers have more digits.
        #expect(large.sent <= small.sent * 3 / 2 + 1024, "bytes sent: \(large.sent) at 4,000 rows, \(small.sent) at 200")
    }

    /// A list of 300 workspaces under a group of `big` members, in a window 600 pt tall: the group fills it.
    static func list(big: Int) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let model = SidebarModel(sections: sections(300, big: big, first: true), activeWorkspaceID: nil)
        model.docDrag = doc()
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        return (list, window)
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
