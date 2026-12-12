import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A drag's gap among a group's members is where the release rests the row. A group lists its pinned members first
/// and the document keeps a dropped row on its own side of them (`cmux-layout-reducer`, `pinned_side`): a pinned row
/// let go among the members with no pin rests at the end of the pinned ones, and a row with no pin let go among the
/// pinned ones rests under them. The gap opened under the pointer and the row then landed somewhere else. The list
/// opens it where the row rests (`SidebarListView.restingAmongPins`, `DropPosition.resting`).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarDragGapRestsAmongPinsTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    static let group = GroupID("g")
    static let members = (0..<5).map { WorkspaceID("m\($0)") }

    /// One open group of five rows over a loose one, on the sidebar document: `m0` and `m1` are pinned in the group,
    /// `m2` to `m4` are not. Every place takes the dragged rows (the acceptance table is the reducer's; its rule is
    /// not this test's).
    static func list() -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        var rows = members.map { SidebarWorkspace(id: $0, title: $0.rawValue) }
        for pinned in 0..<2 { rows[pinned].isPinnedInGroup = true }
        let section = SidebarSection(kind: .machine(machine), nodes: [
            .group(SidebarGroup(id: group, name: "g", color: .green, workspaces: rows)),
            .workspace(SidebarWorkspace(id: WorkspaceID("loose"), title: "loose")),
        ])
        let model = SidebarModel(sections: [section])
        let list = SidebarListView(model: model)
        let keys = ["sec_m_local", group.rawValue, "itm_loose"] + members.map { "itm_" + $0.rawValue }
        model.docDrag = SidebarDocDrag(item: { key in
            switch key {
            case let .workspace(id): "itm_" + id.rawValue
            case let .group(id): id.rawValue
            default: nil
            }
        }, section: { id in
            if case .machine = id { return "sec_m_local" }
            return nil
        }, begin: { dragged in
            Dictionary(uniqueKeysWithValues: keys.map { key in
                (key, dragged.contains(key) ? SidebarDocAcceptance(before: false, into: false, after: false, refusal: "self")
                    : SidebarDocAcceptance(before: true, into: true, after: true))
            })
        }, drop: { _, _ in })
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        list.leftButtonIsDown = { false }
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        return (list, window)
    }

    /// Lifts `id` from its middle and carries it, 6 pt a move, until the pointer is at the middle of the place `over`
    /// had before the lift. Returns the drag and every place among the group's members a move showed its gap at.
    static func carry(_ list: SidebarListView, _ id: WorkspaceID, over: WorkspaceID) throws -> (SidebarListDrag, [Int]) {
        let key = SidebarRowKey.workspace(id)
        let row = try #require(list.displayed.row(for: key), "\(id.rawValue): no row")
        let end = try #require(list.displayed.row(for: .workspace(over)), "\(over.rawValue): no row")
        let start = NSPoint(x: 80, y: row.y + row.height / 2)
        list.press = SidebarPress(key: key, point: start)
        list.beginDrag(try #require(list.press))
        let drag = try #require(list.drag, "\(id.rawValue) did not lift")
        try #require(drag.docItems != nil, "the drag is not on the document")
        let goal = end.y + end.height / 2
        var y = start.y
        var shown: [Int] = []
        while y != goal {
            y = goal > y ? min(goal, y + 6) : max(goal, y - 6)
            list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: y), to: nil))
            if case let .position(position)? = drag.target, position.group == group { shown.append(position.index) }
        }
        return (drag, shown)
    }

    /// A pinned member carried down over the members with no pin: its gap never opens under one of them. With `m0`
    /// lifted the group lists one pinned member, so the lowest place is right under it.
    @Test func aPinnedRowsGapStaysWithTheGroupsPinnedMembers() throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let (list, window) = Self.list()
        defer { window.close() }
        let (drag, shown) = try Self.carry(list, Self.members[0], over: Self.members[3])
        #expect(!shown.isEmpty, "no move showed a gap among the group's members")
        #expect(shown.allSatisfy { $0 <= 1 }, "the gap opened under a member with no pin: places \(shown)")
        guard case let .position(held)? = drag.target else {
            Issue.record("held over a member with no pin, the drag shows no gap: \(String(describing: drag.target))")
            return list.cancelDrag()
        }
        #expect(held.group == Self.group && held.index == 1, "held over a member with no pin, the gap is at \(held)")
        #expect(drag.docTarget?.parent == Self.group.rawValue, "the drop left the group: \(String(describing: drag.docTarget))")
        list.cancelDrag()
    }

    /// A member with no pin carried up over the pinned ones: its gap never opens among them. The group lists two
    /// pinned members, so the highest place is right under them.
    @Test func aPlainRowsGapStaysUnderTheGroupsPinnedMembers() throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let (list, window) = Self.list()
        defer { window.close() }
        let (drag, shown) = try Self.carry(list, Self.members[4], over: Self.members[1])
        #expect(!shown.isEmpty, "no move showed a gap among the group's members")
        #expect(shown.allSatisfy { $0 >= 2 }, "the gap opened among the pinned members: places \(shown)")
        guard case let .position(held)? = drag.target else {
            Issue.record("held over a pinned member, the drag shows no gap: \(String(describing: drag.target))")
            return list.cancelDrag()
        }
        #expect(held.group == Self.group && held.index == 2, "held over a pinned member, the gap is at \(held)")
        list.cancelDrag()
    }
}
