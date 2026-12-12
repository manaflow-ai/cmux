import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A workspace carried over a sidebar by the app's workspace drag (a row that left its own sidebar sideways), here
/// one from another window: no row of this list is the carried one. Through the path the app uses: the list's
/// external drag (`SidebarListView.externalDragMoved`) and the sidebar document's drop table.
///
/// Found in a running copy, 2026-12-09: a member carrying its group's pin mark, carried out of its sidebar sideways
/// and let go at a list's top level, was shown a gap there and came to rest with no mark. The list's own drag shows
/// no gap there: the document's drop table refuses a marked member that place, because a move there drops the mark.
/// The app's drag proposed its slots by the tab drag's rules and never asked the table.
///
/// The list: loose `x`, `y`; group `g1` (`a`, `b`); group `g2` (`c`, `d`); loose `z`. The table is the one the
/// reducer gives a member that carries the pin mark: no place at the list's top level, any place in a group.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarCarriedWorkspaceDropTests {
    static let section = "sec_m_local"
    static let local = SectionID.machine(.local)
    /// A marked member of a group another window draws.
    static let marked = WorkspaceID("w")

    init() { Motion.reduceMotionOverride = true }

    /// The list, its window, and how often the document was asked for a drop table.
    @MainActor final class Rig {
        let model: SidebarModel
        let list: SidebarListView
        let window: NSWindow
        private(set) var begins = 0

        /// `groupsTake`: whether the table takes the carried rows into the groups (false: nowhere in the list).
        init(groupsTake: Bool = true) {
            _ = NSApplication.shared
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            let ws = { (id: String) in SidebarWorkspace(id: WorkspaceID(id), title: id) }
            let model = SidebarModel(sections: [
                SidebarSection(kind: .machine(machine), nodes: [
                    .workspace(ws("x")), .workspace(ws("y")),
                    .group(SidebarGroup(id: GroupID("g1"), name: "One", color: .purple, workspaces: [ws("a"), ws("b")])),
                    .group(SidebarGroup(id: GroupID("g2"), name: "Two", color: .green, workspaces: [ws("c"), ws("d")])),
                    .workspace(ws("z")),
                ]),
            ], activeWorkspaceID: WorkspaceID("x"))
            self.model = model
            let section = SidebarCarriedWorkspaceDropTests.section
            let no = SidebarDocAcceptance(before: false, into: false, after: false, refusal: "pinned")
            var table: [String: SidebarDocAcceptance] = [section: no]
            for key in ["itm_x", "itm_y", "itm_z"] { table[key] = no }
            for key in ["g1", "g2"] { table[key] = SidebarDocAcceptance(before: false, into: groupsTake, after: false) }
            for key in ["itm_a", "itm_b", "itm_c", "itm_d"] { table[key] = SidebarDocAcceptance(before: groupsTake, into: false, after: groupsTake) }
            // A group's document id is its own id, as in the app. `new`: a workspace the document does not place yet.
            model.docDrag = SidebarDocDrag(item: { key in
                switch key {
                case let .workspace(id): id.rawValue == "new" ? nil : "itm_" + id.rawValue
                case let .group(id): id.rawValue
                default: nil
                }
            }, section: { _ in section }, begin: { _ in [:] }, drop: { _, _ in })
            list = SidebarListView(model: model)
            window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
            window.contentView = root
            list.frame = root.bounds
            root.addSubview(list)
            // The table half counts its calls (set after `self` is whole).
            model.docDrag?.begin = { [unowned self] _ in
                begins += 1
                return table
            }
            window.orderFrontRegardless()
            list.reload(animated: false)
            list.layoutSubtreeIfNeeded()
        }

        /// The window point at `y` of the list, mid row.
        func point(_ y: CGFloat) -> NSPoint { list.convert(NSPoint(x: list.bounds.midX, y: y), to: nil) }

        /// Every other point down the list's rows, from the first row's top to under the last.
        func probes() throws -> [CGFloat] {
            let first = try #require(list.displayed.row(for: .workspace(WorkspaceID("x"))), "the list draws no first row")
            let last = try #require(list.displayed.row(for: .workspace(WorkspaceID("z"))), "the list draws no last row")
            return Array(stride(from: first.y + 1, to: last.y + last.height + list.displayed.rowSpacing, by: 2))
        }

        /// What the list offers an external drag at each of `ys`, each asked as a drag that has just come in: the
        /// drop, or nil where it offers none.
        func offers(at ys: [CGFloat], carried: SidebarCarriedDrop?) -> [SidebarTabDrop?] {
            ys.map { y -> SidebarTabDrop? in
                defer { list.externalDragExited() }
                return list.externalDragMoved(windowPoint: point(y), sourceMachine: .local, carried: carried)?.0
            }
        }
    }

    /// The group of a slot between two rows; nil for a top-level slot and for every other offer.
    static func slotGroup(_ drop: SidebarTabDrop?) -> (isSlot: Bool, group: GroupID?) {
        guard case let .newWorkspace(_, group, _)? = drop else { return (false, nil) }
        return (true, group)
    }

    /// Whether `drop` is a slot between two rows at a list's top level.
    static func isTopLevelSlot(_ drop: SidebarTabDrop?) -> Bool {
        let slot = slotGroup(drop)
        return slot.isSlot && slot.group == nil
    }

    /// A member carrying its group's pin mark, carried in from another window: the list offers it no slot at its top
    /// level, and every slot among a group's members, as it offers any workspace. The control is the same points
    /// asked with no carried rows, as a tab is and as every workspace drag was: each top-level slot is offered.
    @Test func aMarkedMemberCarriedInGetsNoSlotAtTheListsTopLevelAndEveryMemberSlot() throws {
        defer { Motion.reduceMotionOverride = nil }
        let rig = Rig()
        defer { rig.window.close() }
        let ys = try rig.probes()
        let plain = rig.offers(at: ys, carried: nil)
        let marked = rig.offers(at: ys, carried: SidebarCarriedDrop(workspaces: [Self.marked]))
        var topLevel = 0
        var groups: Set<GroupID> = []
        for (index, y) in ys.enumerated() {
            if Self.isTopLevelSlot(plain[index]) {
                topLevel += 1
                #expect(marked[index] == nil, "at \(y) the marked member is offered \(String(describing: marked[index])), a top-level slot")
            } else {
                // A member slot, a row, a group's header, or nothing: as for any drag.
                if let group = Self.slotGroup(plain[index]).group { groups.insert(group) }
                #expect(marked[index] == plain[index],
                        "at \(y) the marked member is offered \(String(describing: marked[index])), not \(String(describing: plain[index]))")
            }
        }
        #expect(topLevel > 0, "no probe point is a top-level slot: \(plain)")
        #expect(!groups.isEmpty, "no probe point is a member slot: \(plain)")
    }

    /// The gap. A carried marked member over a member slot opens that slot's gap; moved on to a top-level slot, the
    /// gap closes and none opens. The second move names no carried rows, as the list's own re-hit while it scrolls
    /// does: the drag keeps them. The table is asked for once. Without the carried rows the same top-level slot opens
    /// its gap (the control).
    @Test func theGapClosesWhenACarriedMarkedMemberMovesToATopLevelSlot() throws {
        defer { Motion.reduceMotionOverride = nil }
        let rig = Rig()
        defer { rig.window.close() }
        let ys = try rig.probes()
        let plain = rig.offers(at: ys, carried: nil)
        let memberIndex = try #require(plain.firstIndex { Self.slotGroup($0).group != nil }, "no probe point is a member slot: \(plain)")
        let topIndex = try #require(plain.firstIndex { Self.isTopLevelSlot($0) }, "no probe point is a top-level slot: \(plain)")
        let (member, top) = (ys[memberIndex], ys[topIndex])
        let carried = SidebarCarriedDrop(workspaces: [Self.marked])
        let offered = rig.list.externalDragMoved(windowPoint: rig.point(member), sourceMachine: .local, carried: carried)?.0
        #expect(offered == plain[memberIndex], "the member slot at \(member) is offered as \(String(describing: offered))")
        #expect(rig.list.displayed.gapY != nil, "the member slot's gap did not open")
        let refused = rig.list.externalDragMoved(windowPoint: rig.point(top), sourceMachine: .local)?.0
        #expect(refused == nil, "the top-level slot at \(top) is offered: \(String(describing: refused))")
        #expect(rig.list.displayed.gapY == nil, "a gap is open at \(String(describing: rig.list.displayed.gapY)) with no slot offered")
        rig.list.externalDragExited()
        #expect(rig.begins == 1, "one drag asked the document for \(rig.begins) drop tables")
        let control = rig.list.externalDragMoved(windowPoint: rig.point(top), sourceMachine: .local)?.0
        #expect(control == plain[topIndex], "with no carried rows the top-level slot at \(top) is offered as \(String(describing: control))")
        #expect(rig.list.displayed.gapY != nil, "with no carried rows the top-level slot's gap did not open")
        rig.list.externalDragExited()
    }

    /// The table is asked for the place the drop would write: the row the move is anchored to, before or after it.
    /// The end of the machine's list is the "+" button's drop. On a row the window takes the workspace and nothing
    /// is written to the document, so nothing is refused there. A workspace the document does not place has no
    /// table, and off the document there is none.
    @Test func theTableIsAskedForThePlaceTheDropWouldWrite() throws {
        defer { Motion.reduceMotionOverride = nil }
        let rig = Rig()
        defer { rig.window.close() }
        let (model, local) = (rig.model, Self.local)
        let end = try #require(model.section(local), "the model lists no machine section").nodes.count
        let marked = SidebarCarriedDrop(workspaces: [Self.marked])
        #expect(marked.refuses(.newWorkspace(section: local, group: nil, index: end), model: model), "the end of the list")
        #expect(marked.refuses(.newWorkspace(section: local, group: nil, index: 0), model: model), "the top of the list")
        #expect(marked.refuses(.newWorkspace(section: local, group: nil, index: 3), model: model), "between the two groups")
        #expect(!marked.refuses(.newWorkspace(section: local, group: GroupID("g2"), index: 0), model: model), "first in g2")
        #expect(!marked.refuses(.newWorkspace(section: local, group: GroupID("g2"), index: 2), model: model), "last in g2")
        #expect(!marked.refuses(.intoGroup(GroupID("g1")), model: model), "onto g1's header")
        #expect(!marked.refuses(.intoWorkspace(WorkspaceID("x")), model: model), "onto a row")
        #expect(rig.begins == 1, "seven questions asked the document for \(rig.begins) drop tables")
        let unplaced = SidebarCarriedDrop(workspaces: [WorkspaceID("new")])
        #expect(!unplaced.refuses(.newWorkspace(section: local, group: nil, index: 0), model: model), "a workspace with no item")
        #expect(rig.begins == 1, "a workspace with no item asked for a drop table")
        model.docDrag = nil
        #expect(!SidebarCarriedDrop(workspaces: [Self.marked]).refuses(.newWorkspace(section: local, group: nil, index: 0), model: model),
                "off the document")
    }

    /// A row the table takes nowhere in this list (a pinned workspace over a list): no slot, in a group or out of
    /// one, and no group's header.
    @Test func aRowTheTableTakesNowhereGetsNoSlotAndNoHeader() throws {
        defer { Motion.reduceMotionOverride = nil }
        let rig = Rig(groupsTake: false)
        defer { rig.window.close() }
        let ys = try rig.probes()
        let plain = rig.offers(at: ys, carried: nil)
        let pinned = rig.offers(at: ys, carried: SidebarCarriedDrop(workspaces: [Self.marked]))
        for (index, y) in ys.enumerated() {
            switch plain[index] {
            case .intoWorkspace?, nil:
                #expect(pinned[index] == plain[index], "at \(y): \(String(describing: pinned[index])), not \(String(describing: plain[index]))")
            case .newWorkspace?, .intoGroup?:
                #expect(pinned[index] == nil, "at \(y) the row is offered \(String(describing: pinned[index]))")
            }
        }
        #expect(plain.contains { Self.slotGroup($0).isSlot }, "no probe point is a slot: \(plain)")
    }
}
