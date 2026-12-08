import AppKit
import CmuxNextBridge
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A drag never pins, as in classic cmux (Lucas 2026-11-26: "you should not be allowed to move a workspace that is not
/// pinned above a pinned workspace. the current logic allows you move a workspace above a pinned one and from that it
/// pins that workspace"). The reducer refuses a list workspace beside the pinned rows, beside Home and into Pinned
/// (`drag_begin`'s top tier, `pinned`); with that table, a list row dragged up over the pinned rows shows no drop in
/// Pinned, opens no "Drop here to pin" row, and its release is not sent to Pinned or Top. The lift moves no row (Leo
/// 2026-11-07: "it's super weird how when you drag ANY workspace, it shifts imediately due to that").
///
/// The real list with the Pinned block's three rows and three list rows (`SidebarHomePinnedDragHarness`); the drop
/// is the one move the document is sent.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarDocPinnedDropTests {
    typealias Harness = SidebarHomePinnedDragHarness

    init() { Motion.reduceMotionOverride = true }

    /// Every pinned row's and list row's y in the list.
    static func ys(_ h: Harness) throws -> [String: CGFloat] {
        var ys: [String: CGFloat] = [:]
        for pin in Harness.pins {
            let view = try h.item(pin.id)
            ys[pin.id.rawValue] = h.list.convert(view.bounds, from: view).minY
        }
        for id in Harness.loose { ys[id.rawValue] = h.list.displayed.row(for: .workspace(id))?.y }
        return ys
    }

    @Test func aWorkspaceFromTheListDraggedOverPinnedRowsIsNotPinned() throws {
        defer { Motion.reduceMotionOverride = nil }
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let h = Harness()
        defer { h.close() }
        // The reducer's table for a list workspace: the top sections refuse it, the machine list takes it.
        let topKeys = Set(Harness.pins.map(\.id.rawValue) + [SidebarDocStore.pinnedSection, Harness.home.id.rawValue,
                                                              SidebarLayoutDocument.topSectionID.rawValue])
        let listKeys = [Harness.machineSection] + Harness.loose.map { "itm_" + $0.rawValue }
        h.list.model.docDrag?.begin = { dragged in
            var table: [String: SidebarDocAcceptance] = [:]
            for key in topKeys { table[key] = SidebarDocAcceptance(before: false, into: false, after: false, refusal: "pinned") }
            for key in listKeys {
                table[key] = dragged.contains(key) ? SidebarDocAcceptance(before: false, into: false, after: false, refusal: "self")
                    : SidebarDocAcceptance(before: true, into: key == Harness.machineSection, after: true)
            }
            return table
        }
        let id = Harness.loose[1]
        let row = try #require(h.list.displayed.row(for: .workspace(id)))
        let target = try h.item(Harness.pins[1].id)
        let middle = h.list.convert(target.bounds, from: target).midY
        let before = try Self.ys(h)
        let start = NSPoint(x: 80, y: row.y + row.height / 2)
        h.list.press = SidebarPress(key: .workspace(id), point: start)
        h.list.beginDrag(try #require(h.list.press))
        #expect(h.list.drag != nil, "the list row did not lift")
        h.settle()
        for (key, y) in try Self.ys(h) where key != id.rawValue {
            #expect(abs((before[key] ?? y) - y) <= 0.5, "the lift moved \(key) from \(before[key] ?? 0) to \(y)")
        }
        var y = start.y
        while y > middle {
            y = max(middle, y - 3)
            h.list.updateDrag(windowPoint: h.list.convert(NSPoint(x: start.x, y: y), to: nil))
            let section = h.list.drag?.docTarget?.section
            #expect(section != SidebarDocStore.pinnedSection && section != SidebarLayoutDocument.topSectionID.rawValue,
                    "the drag shows a drop in a top section at y \(y): \(String(describing: h.list.drag?.docTarget))")
        }
        #expect(h.list.drag?.openZone != SidebarDocStore.pinnedSection, "a \"Drop here to pin\" row opened")
        h.list.finishDrag()
        h.finishFlights()
        for (items, target) in h.drops {
            #expect(target.section != SidebarDocStore.pinnedSection && target.section != SidebarLayoutDocument.topSectionID.rawValue,
                    "\(items) dropped into a top section: \(target)")
        }
        h.expectEveryRowAtRest("after a list row dragged over the pinned rows")
    }

    @Test func anUnpinnedWorkspaceDragsIntoAPinnedGroupInPlace() throws {
        defer { Motion.reduceMotionOverride = nil }
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        _ = NSApplication.shared
        let pinnedSection = SidebarDocStore.pinnedSection
        let groupID = GroupID("gp")
        let m1 = WorkspaceID("ws-m1"), m2 = WorkspaceID("ws-m2")
        let u1 = WorkspaceID("ws-u1"), u2 = WorkspaceID("ws-u2")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinnedSection, region: .top)), nodes: [
                .group(SidebarGroup(id: groupID, name: "Pinned Group", workspaces: [
                    SidebarWorkspace(id: m1, title: "m1"),
                    SidebarWorkspace(id: m2, title: "m2"),
                ])),
            ]),
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(SidebarWorkspace(id: u1, title: "u1")),
                .workspace(SidebarWorkspace(id: u2, title: "u2")),
            ]),
        ])
        var drops: [([String], SidebarDocTarget)] = []
        model.docDrag = SidebarDocDrag(item: { key in
            switch key {
            case let .workspace(id): "itm_" + id.rawValue
            case let .group(id): id.rawValue
            default: nil
            }
        }, section: { id in
            if case .machine = id { return Harness.machineSection }
            return nil
        }, begin: { dragged in
            // Mirrors sidebar_doc/accept.rs: top-level sec_pinned is refused, inside gp is allowed.
            var table: [String: SidebarDocAcceptance] = [
                pinnedSection: SidebarDocAcceptance(before: false, into: false, after: false, refusal: "pinned"),
                groupID.rawValue: SidebarDocAcceptance(before: false, into: true, after: false),
                Harness.machineSection: SidebarDocAcceptance(before: false, into: true, after: false),
            ]
            for ws in [m1, m2, u1, u2] {
                let key = "itm_" + ws.rawValue
                table[key] = dragged.contains(key)
                    ? SidebarDocAcceptance(before: false, into: false, after: false, refusal: "self")
                    : SidebarDocAcceptance(before: true, into: false, after: true)
            }
            return table
        }, drop: { items, target in
            drops.append((items, target))
        })
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 260, height: 420), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 420))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        list.leftButtonIsDown = { false }
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()

        let startRow = try #require(list.displayed.row(for: .workspace(u1)))
        let memberRow = try #require(list.displayed.row(for: .workspace(m1)))
        let start = NSPoint(x: 80, y: startRow.y + startRow.height / 2)
        list.press = SidebarPress(key: .workspace(u1), point: start)
        list.beginDrag(try #require(list.press))
        #expect(list.drag != nil)

        // Drag u1 up onto m1 inside the pinned group.
        let targetY = memberRow.y + memberRow.height * 0.25
        var y = start.y
        while y > targetY {
            y = max(targetY, y - 4)
            list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: y), to: nil))
        }
        #expect(list.drag?.docTarget?.section == pinnedSection)
        #expect(list.drag?.docTarget?.parent == groupID.rawValue)
        // In-place reorder must move the hidden slot into the pinned group (not leave it in the machine list).
        #expect(list.displayed.row(for: .workspace(u1))?.section == .custom(pinnedSection))
        #expect(list.displayed.row(for: .workspace(u1))?.group == groupID)

        list.finishDrag()
        list.endLanding()
        #expect(drops.count == 1)
        #expect(drops.first?.0 == ["itm_" + u1.rawValue])
        #expect(drops.first?.1.section == pinnedSection)
        #expect(drops.first?.1.parent == groupID.rawValue)
    }

    @Test func tabDropResolvesAndPlacesIntoPinnedWorkspaceGroup() throws {
        let pinnedSection = SectionID.custom(SidebarDocStore.pinnedSection)
        let gp = GroupID("gp"), gc = GroupID("gc")
        let m1 = WorkspaceID("m1"), m2 = WorkspaceID("m2"), u1 = WorkspaceID("u1")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let sections: [SidebarSection] = [
            SidebarSection(kind: .custom(SidebarCustomSection(id: SidebarDocStore.pinnedSection, region: .top)), nodes: [
                .group(SidebarGroup(id: gp, name: "Pinned Open", workspaces: [SidebarWorkspace(id: m1, title: "m1")])),
                .group(SidebarGroup(id: gc, name: "Pinned Closed", workspaces: [SidebarWorkspace(id: m2, title: "m2")], isCollapsed: true)),
            ]),
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(SidebarWorkspace(id: u1, title: "u1")),
            ]),
        ]
        let layout = SidebarLayout.make(sections: sections, metrics: SidebarLayoutMetrics(), options: SidebarLayoutOptions())
        let rules = try #require(DropResolver.TabDragRules(base: layout, sections: sections, sourceMachine: .local))

        let gpRow = try #require(layout.row(for: .group(gp)))
        let m1Row = try #require(layout.row(for: .workspace(m1)))
        let gcRow = try #require(layout.row(for: .group(gc)))

        // Top edge of pinned group header refuses with .pinnedArea; member middle drops into workspace; bottom edge opens slot in gp.
        #expect(rules.drop(y: gpRow.y + gpRow.height * 0.1) == nil)
        #expect(rules.refusal(y: gpRow.y + gpRow.height * 0.1)?.reason == .pinnedArea)
        #expect(rules.drop(y: m1Row.y + m1Row.height * 0.5) == .intoWorkspace(m1))
        #expect(rules.drop(y: m1Row.y + m1Row.height * 0.9) == .newWorkspace(section: pinnedSection, group: gp, index: 1))
        #expect(rules.drop(y: gcRow.y + gcRow.height * 0.5) == .intoGroup(gc))

        // WorkspaceSlot resolves both a captured gap and endOfGroup in a pinned doc section for the owning machine only.
        let gap = try #require(WorkspaceGap(DropPosition(section: pinnedSection, group: gp, index: 1), in: sections))
        #expect(WorkspaceSlot.gap(gap).position(moving: ["new"], section: .machine(.local), in: sections)
            == DropPosition(section: pinnedSection, group: gp, index: 1))
        #expect(WorkspaceSlot.gap(gap).position(moving: ["new"], section: .machine(MachineID("cloud")), in: sections) == nil)
        #expect(WorkspaceSlot.endOfGroup(gc).position(moving: ["new"], section: .machine(.local), in: sections)
            == DropPosition(section: pinnedSection, group: gc, index: 1))
        #expect(WorkspaceSlot.endOfGroup(gc).position(moving: ["new"], section: .machine(MachineID("cloud")), in: sections) == nil)
    }

    @Test func newWorkspaceInPinnedGroupStaysInsidePinnedGroup() throws {
        let pinnedSection = SectionID.custom(SidebarDocStore.pinnedSection)
        let gp = GroupID("gp")
        let m1 = WorkspaceID("m1"), m2 = WorkspaceID("m2"), u1 = WorkspaceID("u1")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let sections: [SidebarSection] = [
            SidebarSection(kind: .custom(SidebarCustomSection(id: SidebarDocStore.pinnedSection, region: .top)), nodes: [
                .group(SidebarGroup(id: gp, name: "12/7/26 sessions", workspaces: [
                    SidebarWorkspace(id: m1, title: "m1"),
                    SidebarWorkspace(id: m2, title: "m2"),
                ])),
            ]),
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(SidebarWorkspace(id: u1, title: "u1")),
            ]),
        ]
        // Clicking + on the pinned group header under .top / .afterCurrent / .bottom places inside gp, not outside.
        let topRule = NewWorkspaceDefaultSlot(placement: .top, current: nil)
        let topSlot = topRule.slot(inGroup: gp, members: [m1.rawValue, m2.rawValue])
        #expect(topSlot.position(moving: ["new"], section: .machine(.local), in: sections)
            == DropPosition(section: pinnedSection, group: gp, index: 0))

        let afterCurrentRule = NewWorkspaceDefaultSlot(placement: .afterCurrent, current: m1.rawValue)
        let afterSlot = afterCurrentRule.slot(inGroup: gp, members: [m1.rawValue, m2.rawValue])
        #expect(afterSlot.position(moving: ["new"], section: .machine(.local), in: sections)
            == DropPosition(section: pinnedSection, group: gp, index: 1))

        let bottomRule = NewWorkspaceDefaultSlot(placement: .bottom, current: nil)
        let bottomSlot = bottomRule.slot(inGroup: gp, members: [m1.rawValue, m2.rawValue])
        #expect(bottomSlot.position(moving: ["new"], section: .machine(.local), in: sections)
            == DropPosition(section: pinnedSection, group: gp, index: 2))

        // Cmd-N while focused on a workspace inside the pinned group also stays inside the pinned group.
        let cmdNTop = NewWorkspaceDefaultSlot(placement: .top, current: m2.rawValue)
        #expect(cmdNTop.slot(for: "new", section: .machine(.local), in: sections, home: nil) == .top(anchor: m2.rawValue))
        #expect(WorkspaceSlot.top(anchor: m2.rawValue).position(moving: ["new"], section: .machine(.local), in: sections)
            == DropPosition(section: pinnedSection, group: gp, index: 0))

        // Provisional creating row also inserts inside the pinned group immediately at press time.
        let pending = PendingWorkspaceRow(
            id: "new", window: "w1", machine: .local,
            face: SidebarWorkspace(id: WorkspaceID("new"), title: "workspace-new"),
            slot: topSlot, byDefault: nil
        )
        let withPending = PendingWorkspaceRow.adding([pending], to: sections, home: nil, catchingUp: false)
        let groupMembers = withPending.first(where: { $0.id == pinnedSection })?.nodes.compactMap { node -> [WorkspaceID]? in
            if case let .group(g) = node, g.id == gp { return g.workspaces.map(\.id) }
            return nil
        }.first
        #expect(groupMembers == [WorkspaceID("new"), m1, m2])

        // Works even when the machine section has no loose rows yet (only the pinned group exists).
        let pinnedOnly = [sections[0]]
        #expect(topSlot.position(moving: ["new"], section: .machine(.local), in: pinnedOnly)
            == DropPosition(section: pinnedSection, group: gp, index: 0))

        // Cross-machine create never lands in a local pinned group.
        #expect(WorkspaceSlot.below(m1.rawValue).position(moving: ["new"], section: .machine(MachineID("cloud")), in: sections) == nil)
    }
}
