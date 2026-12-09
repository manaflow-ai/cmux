import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Leo 2026-10-20 ("unnecessary multi-sidebar walks"): clicking between rows re-laid the sidebar out, and rows
/// jumped, then settled. A click or a selection moves no row, and a move changes the order once, to where it
/// lands. Manual order is the truth; attention order lives only in the Priority view.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarClickMovesNoRowTests {
    private static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    private static func ws(_ id: String) -> CmuxNextSidebar.SidebarWorkspace {
        CmuxNextSidebar.SidebarWorkspace(id: WorkspaceID(id), title: id)
    }

    /// The local machine's section with the workspaces `ids`, in that order (the daemon's rows).
    private static func sections(_ ids: [Int]) -> [CmuxNextSidebar.SidebarSection] {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: ids.map {
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64($0)), key: nil,
                              resourceID: ResourceID(rawValue: "ws-\($0)"), name: "w\($0)")
        }))
        return SidebarMapping.shared.sections(store.sidebarSections, machine: machine)
    }

    /// `sections` with the first section's rows in `order` (indices into its rows).
    private static func reordered(_ sections: [CmuxNextSidebar.SidebarSection], _ order: [Int]) -> [CmuxNextSidebar.SidebarSection] {
        var result = sections
        let rows = sections[0].workspaces
        result[0] = CmuxNextSidebar.SidebarSection(kind: sections[0].kind, nodes: order.map { .workspace(rows[$0]) })
        return result
    }

    /// A sidebar in a window that is never ordered front, so nothing animates.
    private static func sidebar(_ model: SidebarModel) -> (SidebarView, NSWindow) {
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(sidebar)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.renderNow()
        sidebar.list.reload(animated: false, fromModel: true)
        return (sidebar, window)
    }

    /// Each drawn row's top, by key.
    private static func tops(_ list: SidebarListView) -> [SidebarRowKey: CGFloat] {
        Dictionary(list.displayed.rows.map { ($0.key, $0.y) }, uniquingKeysWith: { first, _ in first })
    }

    private static func drawnOrder(_ list: SidebarListView) -> [WorkspaceID] {
        list.displayed.rows.compactMap { if case let .workspace(id) = $0.key { id } else { nil } }
    }

    /// A collapsed group draws its header and no member, the active workspace's row neither (user, 2026-12-08: "if
    /// the group is collapsed everything in it should be hidden, no exceptions, not even the active workspace").
    /// Selecting a row outside it, selecting a member inside it and laying the list out again move no row and open
    /// no group; opening the group brings every member back with the active one marked, and folding it again takes
    /// the active row away with the others.
    @Test func aCollapsedGroupHidesItsActiveMemberAndASelectionMovesNoRow() {
        let g = GroupID("g")
        let (a, b1, b2, c, d) = (WorkspaceID("a"), WorkspaceID("b1"), WorkspaceID("b2"), WorkspaceID("c"), WorkspaceID("d"))
        let group = SidebarGroup(id: g, name: "g", color: .purple, isCollapsed: true, workspaces: [Self.ws("b1"), Self.ws("b2")])
        let model = SidebarModel(sections: [
            SidebarSection(kind: .machine(Self.machine), nodes: [.workspace(Self.ws("a")), .group(group), .workspace(Self.ws("c")), .workspace(Self.ws("d"))]),
        ], activeWorkspaceID: b1)
        let (sidebar, window) = Self.sidebar(model)
        defer { window.close() }
        let list = sidebar.list
        let folded: [SidebarRowKey] = [.workspace(a), .group(g), .workspace(c), .workspace(d)]
        func keys() -> [SidebarRowKey] { list.displayed.rows.map(\.key) }
        let before = Self.tops(list)
        #expect(keys() == folded, "the collapsed group draws a row for its active member: \(keys())")
        #expect(list.selectedRowKey == .group(g), "the header does not stand for the workspace its group hides")

        // Another workspace is focused: the row that was never drawn stays away, and no row moves.
        model.selectedItem = .workspace(c)
        sidebar.renderNow()
        #expect(Self.tops(list) == before, "selecting outside the group moved rows: \(before) became \(Self.tops(list))")
        #expect(list.selectedRowKey == .workspace(c))

        // A member is selected while its group is folded (a key, the palette, a notification and the CLI all set
        // this one property): no row, and the group stays closed.
        model.selectedItem = .workspace(b2)
        sidebar.renderNow()
        #expect(Self.tops(list) == before, "selecting a member of a collapsed group drew a row: \(keys())")
        #expect(model.group(g)?.isCollapsed == true, "selecting a member opened its collapsed group")
        #expect(list.selectedRowKey == .group(g))

        // Leaving it, and a later full layout (any structural set), draw the same rows: the group keeps no member.
        model.selectedItem = .workspace(a)
        sidebar.renderNow()
        #expect(Self.tops(list) == before, "leaving the hidden member drew a row: \(keys())")
        list.reload(animated: false, fromModel: true)
        #expect(Self.tops(list) == before, "the next layout drew a member of the collapsed group: \(keys())")

        // Opened, the group lists every member, with the active one marked.
        model.selectedItem = .workspace(b2)
        sidebar.renderNow()
        model.setGroupCollapsed(g, false)
        #expect(keys() == [.workspace(a), .group(g), .workspace(b1), .workspace(b2), .workspace(c), .workspace(d)], "opened: \(keys())")
        #expect(list.selectedRowKey == .workspace(b2), "the opened group does not mark its active member")

        // Folded with the active member inside, its row leaves in the fold's own splice, with the others.
        model.setGroupCollapsed(g, true)
        #expect(keys() == folded, "the fold kept a member row: \(keys())")
        #expect(list.selectedRowKey == .group(g))
        list.reload(animated: false, fromModel: true)
        #expect(Self.tops(list) == before, "the layout after the fold differs from the fold's own rows")
    }

    /// Up and Down from a workspace its collapsed group hides step from the group's place: Down selects the row under
    /// the group, Up the row above it. The hidden workspace is no stop of its own, and without the group standing
    /// for it the walk started over at the list's first or last row.
    @Test func arrowsStepFromTheGroupThatHidesTheActiveWorkspace() throws {
        let g = GroupID("g")
        let group = SidebarGroup(id: g, name: "g", color: .purple, isCollapsed: true, workspaces: [Self.ws("b1"), Self.ws("b2")])
        let steps: [(key: Int, code: UInt16, lands: String)] = [(NSDownArrowFunctionKey, 125, "c"), (NSUpArrowFunctionKey, 126, "a2")]
        for step in steps {
            let model = SidebarModel(sections: [
                SidebarSection(kind: .machine(Self.machine), nodes: [.workspace(Self.ws("a")), .workspace(Self.ws("a2")), .group(group),
                                                                    .workspace(Self.ws("c")), .workspace(Self.ws("d"))]),
            ], activeWorkspaceID: WorkspaceID("b1"))
            let (sidebar, window) = Self.sidebar(model)
            defer { window.close() }
            let text = String(Character(try #require(UnicodeScalar(step.key))))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, characters: text,
                                                      charactersIgnoringModifiers: text, isARepeat: false, keyCode: step.code))
            #expect(SidebarGroupKeys(list: sidebar.list).handle(event, flags: []), "the list left the arrow to the window")
            #expect(model.activeWorkspaceID == WorkspaceID(step.lands),
                    "the arrow went to \(String(describing: model.activeWorkspaceID)), not to \(step.lands)")
            #expect(model.group(g)?.isCollapsed == true, "the arrow opened the group")
        }
    }

    /// A change nobody asked for that lands in the same turn as a click (an agent's reorder) waits while the
    /// pointer is over the rows, as it does without the click: the click draws its selection only.
    @Test func aClickDoesNotShowAWaitingReorder() throws {
        let start = Self.sections([1, 2, 3, 4])
        let model = SidebarModel(sections: start)
        let (sidebar, window) = Self.sidebar(model)
        defer { window.close() }
        let list = sidebar.list
        var pointerOver = true
        list.pointerIsOverList = { _ in pointerOver }
        let before = Self.drawnOrder(list)
        let tops = Self.tops(list)

        let clicked = start[0].workspaces[2].id
        model.selectedItem = .workspace(clicked)
        model.sections = Self.reordered(start, [3, 0, 1, 2])
        sidebar.renderNow()
        #expect(Self.drawnOrder(list) == before, "the click showed a reorder nobody asked for")
        #expect(Self.tops(list) == tops, "a row moved on the click")
        #expect(list.selectedRowKey == .workspace(clicked), "the click did not draw its selection")

        // The pointer leaves: the held reorder shows, in one step.
        pointerOver = false
        let exit = try #require(NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                       trackingNumber: 0, userData: nil))
        list.mouseExited(with: exit)
        #expect(Self.drawnOrder(list) == model.sections[0].workspaces.map(\.id), "the held reorder did not show when the pointer left")
    }

    /// A move shows once, at its final order: the pending edit masks the daemon's partial echo (one step of a
    /// several-command placement) and the settle after the store holds it.
    @Test func aMoveChangesTheOrderOnce() {
        let start = Self.sections([1, 2, 3, 4])
        let model = SidebarModel(sections: [])
        let rows = SidebarRows(model: model, document: { nil })
        var orders: [[String]] = []
        func record() {
            let order = model.sections.flatMap(\.workspaces).map(\.title)
            if orders.last != order { orders.append(order) }
        }
        rows.show(start)
        record()
        let moving = [start[0].workspaces[2].id, start[0].workspaces[3].id]
        let edit = rows.edits.add(.reorder(moving, to: DropPosition(section: start[0].id, index: 0)))
        record()
        rows.show(Self.reordered(start, [2, 0, 1, 3])) // the first command's echo
        record()
        rows.show(Self.reordered(start, [2, 3, 0, 1])) // the second's
        record()
        rows.edits.settle(edit)
        record()
        #expect(orders == [["w1", "w2", "w3", "w4"], ["w3", "w4", "w1", "w2"]], "the move showed \(orders.count - 1) order changes: \(orders)")
    }
}
