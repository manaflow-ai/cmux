import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// The Metal list (`SidebarMetalList`, `CMUX_METAL_LIST=1`) keeps the list's own drag: the same press, lift, carry,
/// drop and refusal code runs whether the rows draw with views or with Metal. Each case here runs on two real lists in
/// scroll views, one drawing with its row views and one with Metal, and expects the same drops sent to the document and
/// the same rows after them; on the Metal list, the Metal rows follow the list's rows after every step.
///
/// The case map (`~/Development/reports/metal-sidebar/msb-mac-metal.md`, "Drag case map") names each case and its test.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalDragParityTests {
    static let section = "sec"

    init() { Motion.reduceMotionOverride = true }

    /// One list in a scroll view of `height` points: loose `w1`..`w3`, open group `g` (`m1`, `m2`), collapsed group `c`
    /// (`c1`, `c2`), empty group `e`, then loose `w4`..`w24` running past the bottom.
    @MainActor final class Run {
        let list: SidebarListView
        let window: NSWindow
        let scroll: NSScrollView
        var drops: [[String: String]] = []
        /// The document refuses the next drop (`SidebarDocStore.refusedNotification`), as the daemon does.
        var refuses = false

        /// The fixture's rows (`fixture`), or `nodes` instead.
        static func fixture(loose: Int = 24, edit: (String, inout SidebarWorkspace) -> Void = { _, _ in }) -> [SidebarNode] {
            func ws(_ id: String) -> SidebarWorkspace {
                var workspace = SidebarWorkspace(id: WorkspaceID(id), title: id)
                edit(id, &workspace)
                return workspace
            }
            var nodes: [SidebarNode] = ["w1", "w2", "w3"].map { .workspace(ws($0)) }
            nodes.append(.group(SidebarGroup(id: GroupID("g"), name: "Open", color: .purple, workspaces: [ws("m1"), ws("m2")])))
            nodes.append(.group(SidebarGroup(id: GroupID("c"), name: "Closed", color: .blue, isCollapsed: true, workspaces: [ws("c1"), ws("c2")])))
            nodes.append(.group(SidebarGroup(id: GroupID("e"), name: "Empty", color: .green, workspaces: [])))
            if loose >= 4 { nodes += (4...loose).map { .workspace(ws("w\($0)")) } }
            return nodes
        }

        init(metal: Bool, height: CGFloat = 320, nodes: [SidebarNode] = Run.fixture(), appearance: NSAppearance.Name? = nil) {
            _ = NSApplication.shared
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            let model = SidebarModel(sections: nodes.isEmpty ? [] : [SidebarSection(kind: .machine(machine), nodes: nodes)],
                                     activeWorkspaceID: WorkspaceID("w1"))
            list = SidebarListView(model: model)
            window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            if let appearance { window.appearance = NSAppearance(named: appearance) }
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: height))
            window.contentView = root
            scroll = NSScrollView(frame: root.bounds)
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.contentView.drawsBackground = false
            scroll.documentView = list
            root.addSubview(scroll)
            model.docDrag = SidebarDocDrag(item: { key in
                switch key {
                case let .workspace(id): "w_\(id.rawValue)"
                case let .group(group): "g_\(group.rawValue)"
                default: nil
                }
            }, section: { _ in SidebarMetalDragParityTests.section }, begin: { _ in [:] }, drop: { _, _ in })
            model.docDrag?.drop = { [weak self] items, target in
                guard let self else { return }
                drops.append(["items": items.joined(separator: ","), "target": "\(target)"])
                if refuses {
                    refuses = false
                    // global-notice-allow: the list's settle observer (SidebarListView.init) listens on the default center, as the store posts it
                    NotificationCenter.default.post(name: SidebarDocStore.refusedNotification, object: nil)
                }
            }
            window.orderFrontRegardless()
            list.fitToClip()
            SidebarMetalList.force(list, metal)
            list.reload(animated: false)
            list.metal?.flush()
        }

        func close() { window.close() }

        /// The rows as the list lays them out now.
        var rows: [String] { list.displayed.rows.map { SidebarMetalRow.id($0.key) } }

        /// The list's rows the Metal list holds (`SidebarMetalWindow`: those near the visible ones); every row with no
        /// Metal list.
        var heldRows: [String] {
            guard let metal = list.metal else { return rows }
            return list.displayed.rows[metal.held.rows].map { SidebarMetalRow.id($0.key) }
        }

        /// Whether the rows the Metal list holds reach past the visible ones (`SidebarMetalWindow.covers`).
        var heldCoversClip: Bool {
            list.metal?.held.covers(scroll.contentView.bounds, count: list.displayed.rows.count) ?? true
        }

        /// The Metal list's rows once it took the list's state (nil: no Metal list).
        func metalRows() -> [String]? {
            guard let metal = list.metal else { return nil }
            metal.flush()
            return metal.view.engine.items.map(\.row.id)
        }

        func row(_ key: SidebarRowKey) throws -> SidebarRow { try #require(list.displayed.row(for: key)) }

        /// Scrolls the clip so the list's `y` is at its top.
        func scroll(toY y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            list.clipMoved()
        }

        /// Presses `key`'s row, lifts it and carries the card so its top moves by `dy(card)`, in six steps (the Metal
        /// list takes the list's state after each, as at the end of a run loop turn).
        func drag(_ key: SidebarRowKey, by dy: (_ card: CGRect) throws -> CGFloat) throws {
            let row = try row(key)
            let start = NSPoint(x: 80, y: row.y + row.height / 2)
            list.press = SidebarPress(key: row.key, point: start)
            list.beginDrag(try #require(list.press))
            let card = try #require(list.drag?.lift.frame, "\(key) did not lift")
            let distance = try dy(card)
            for step in 1...6 {
                list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: start.y + distance * CGFloat(step) / 6), to: nil))
                list.metal?.flush()
            }
        }

        func drop() {
            list.finishDrag()
            if let landing = list.landing { list.finishLand(landing, then: nil) }
            list.metal?.flush()
        }
    }

    /// One case on both lists: the same drops and rows, and the Metal rows following the Metal list's rows.
    static func both(_ name: String, height: CGFloat = 320, _ body: (Run) throws -> Void) throws {
        var results: [(drops: [[String: String]], rows: [String])] = []
        for metal in [false, true] {
            let run = Run(metal: metal, height: height)
            defer { run.close() }
            #expect((run.list.metal != nil) == metal, "\(name): the Metal list is \(metal ? "missing" : "attached")")
            try body(run)
            if metal {
                #expect(run.metalRows() == run.heldRows, "\(name): the Metal rows are not the list's rows near the visible ones")
                #expect(run.heldCoversClip, "\(name): the visible rows are not among the Metal list's rows")
                #expect(run.list.rowViews.count < run.rows.count, "\(name): the Metal list realized every row")
            }
            results.append((run.drops, run.rows))
        }
        #expect(results[0].drops == results[1].drops, "\(name): drops differ, views \(results[0].drops) vs Metal \(results[1].drops)")
        #expect(results[0].rows == results[1].rows, "\(name): rows differ after the drop")
    }

    static func ws(_ id: String) -> SidebarRowKey { .workspace(WorkspaceID(id)) }
    static func group(_ id: String) -> SidebarRowKey { .group(GroupID(id)) }

    // MARK: Ends of the list

    @Test func aRowDraggedToTheTopEnd() throws {
        try Self.both("top end") { run in
            let w1 = try run.row(Self.ws("w1"))
            try run.drag(Self.ws("w3")) { card in w1.y + w1.height / 2 - 1 - card.minY }
            run.drop()
            #expect(run.drops.count == 1)
        }
    }

    @Test func aRowDraggedToTheBottomEndOffScreenRowsUnloaded() throws {
        try Self.both("bottom end") { run in
            let last = try run.row(Self.ws("w24"))
            run.scroll(toY: max(0, last.y + last.height - 320))
            try run.drag(Self.ws("w22")) { card in last.y + last.height / 2 + 1 - card.maxY }
            run.drop()
            #expect(run.drops.count == 1)
        }
    }

    // MARK: Group boundaries

    @Test func aLooseRowOverAMembersUpperHalfJoinsTheGroup() throws {
        try Self.both("upper half joins") { run in
            let m1 = try run.row(Self.ws("m1"))
            try run.drag(Self.ws("w3")) { card in m1.y + m1.height / 4 - card.maxY + card.height / 2 }
            run.drop()
        }
    }

    @Test func aLastMemberPastItsGroupsEndLeavesIt() throws {
        try Self.both("lower half leaves") { run in
            let c = try run.row(Self.group("c"))
            try run.drag(Self.ws("m2")) { card in c.y + c.height / 2 + 1 - card.maxY }
            run.drop()
        }
    }

    @Test func aRowDraggedIntoAGroupBetweenMembers() throws {
        try Self.both("into a group") { run in
            let m2 = try run.row(Self.ws("m2"))
            try run.drag(Self.ws("w1")) { card in m2.y + m2.height / 2 + 1 - card.maxY }
            run.drop()
        }
    }

    @Test func aMemberDraggedOutAboveItsHeader() throws {
        try Self.both("out of a group") { run in
            let w2 = try run.row(Self.ws("w2"))
            try run.drag(Self.ws("m1")) { card in w2.y + w2.height / 2 - 1 - card.minY }
            run.drop()
        }
    }

    @Test func aMemberReordersInsideItsGroup() throws {
        try Self.both("inside a group") { run in
            let m1 = try run.row(Self.ws("m1"))
            try run.drag(Self.ws("m2")) { card in m1.y + m1.height / 2 - 1 - card.minY }
            run.drop()
            #expect(run.drops.first?["target"] == "\(SidebarDocTarget(section: Self.section, parent: "g_g", before: "w_m1"))")
        }
    }

    // MARK: Onto group headers

    /// The card's centre on a header's middle: open, collapsed and empty groups.
    @Test(arguments: ["g", "c", "e"]) func aRowDroppedOnAGroupHeadersMiddle(_ id: String) throws {
        try Self.both("onto header \(id)") { run in
            let header = try run.row(Self.group(id))
            try run.drag(Self.ws("w1")) { card in header.y + header.height / 2 - card.midY }
            run.drop()
        }
    }

    // MARK: Sequences and changes

    @Test func twoDragsOneRightAfterTheOther() throws {
        try Self.both("rapid drags") { run in
            let w1 = try run.row(Self.ws("w1"))
            try run.drag(Self.ws("w3")) { card in w1.y + w1.height / 2 - 1 - card.minY }
            run.list.finishDrag()
            let w2 = try run.row(Self.ws("w2"))
            try run.drag(Self.ws("w1")) { card in w2.y + w2.height / 2 + 1 - card.maxY }
            run.drop()
            #expect(run.drops.count == 2)
        }
    }

    @Test func aWorkspaceOpensWhileARowIsCarried() throws {
        try Self.both("live update") { run in
            let w2 = try run.row(Self.ws("w2"))
            try run.drag(Self.ws("w1")) { card in w2.y + w2.height / 2 + 1 - card.maxY }
            var sections = run.list.model.sections
            sections[0].nodes.insert(.workspace(SidebarWorkspace(id: WorkspaceID("new"), title: "new")), at: 0)
            run.list.model.sections = sections
            _ = run.list.showModelChange(animates: false)
            run.list.metal?.flush()
            run.drop()
            #expect(run.drops.count == 1)
        }
    }

    @Test func aRefusedDropPutsTheRowsBack() throws {
        try Self.both("refused drop") { run in
            let before = run.rows
            run.refuses = true
            let w1 = try run.row(Self.ws("w1"))
            try run.drag(Self.ws("w3")) { card in w1.y + w1.height / 2 - 1 - card.minY }
            run.drop()
            #expect(run.rows == before, "the rows did not go back after the refusal")
        }
    }

    // MARK: Metal-only

    /// While a row is carried the Metal list draws every row but the carried one (the card draws it), and the list's own
    /// row views draw nothing.
    @Test func theMetalListLeavesTheCarriedRowToTheCard() throws {
        let run = Run(metal: true)
        defer { run.close() }
        let metal = try #require(run.list.metal)
        let w2 = try run.row(Self.ws("w2"))
        try run.drag(Self.ws("w1")) { card in w2.y + w2.height / 2 + 1 - card.maxY }
        #expect(metal.leavesSlot(Self.ws("w1"), in: run.list), "the carried row still draws in the Metal list")
        for view in run.list.rowViews.values where view.superview === run.list {
            #expect(view.layer?.isHidden == true || view.key == run.list.stuckHeader?.key, "\(view.key) still draws itself")
        }
        run.drop()
        #expect(!metal.leavesSlot(Self.ws("w1"), in: run.list))
    }
}
