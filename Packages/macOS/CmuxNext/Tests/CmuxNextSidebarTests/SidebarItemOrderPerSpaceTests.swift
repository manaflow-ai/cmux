import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The Cmd-1…9 order of a space the person comes back to. The model kept one order, so every space switch laid out
/// every row of the space again to number it, also when no row had changed. It keeps one per space now. Each test
/// changes the first space while the second one shows, comes back, and compares with a new model of the same rows.
@MainActor @Suite(.serialized) struct SidebarItemOrderPerSpaceTests {
    private static let (first, second) = (ProfileKey("space-a"), ProfileKey("space-b"))
    private static let work = GroupID("work")

    private static func row(_ id: String) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID(id), title: id) }

    private static func sections(_ nodes: [SidebarNode], pinned: [SidebarWorkspace] = []) -> [SidebarSection] {
        let machine = SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: nodes)
        return pinned.isEmpty ? [machine] : [SidebarSection(kind: .pinned, nodes: pinned.map { .workspace($0) }), machine]
    }

    private static func group(_ members: [SidebarWorkspace], collapsed: Bool = false) -> SidebarNode {
        .group(SidebarGroup(id: work, name: "Work", color: .red, isCollapsed: collapsed, workspaces: members))
    }

    private static let plain: [SidebarNode] = [.workspace(row("one")), group([row("two"), row("three")]), .workspace(row("four")), .workspace(row("five"))]

    /// The order after a switch away and back, with `changed` as the first space's rows then, and the rows laid out for it.
    private func comeBack(to changed: [SidebarSection], from start: [SidebarSection] = sections(plain),
                          _ settings: (SidebarModel) -> Void = { _ in }) -> (order: SidebarItemOrder, laidOut: Int) {
        let model = SidebarModel(sections: start)
        model.profiles = [SidebarProfile(id: Self.first, name: "A"), SidebarProfile(id: Self.second, name: "B")]
        model.activeProfileID = Self.first
        settings(model)
        _ = model.itemOrder
        model.activeProfileID = Self.second
        model.sections = Self.sections([.workspace(Self.row("other"))])
        #expect(model.itemOrder.rows == [.workspace(WorkspaceID("other"))])
        model.activeProfileID = Self.first
        model.sections = changed
        _ = SidebarPerfCounters.report(reset: true)
        let order = model.itemOrder
        return (order, SidebarPerfCounters.report(reset: true)["layout_rows"] ?? 0)
    }

    private func fresh(_ sections: [SidebarSection], _ settings: (SidebarModel) -> Void = { _ in }) -> SidebarItemOrder {
        let model = SidebarModel(sections: sections)
        model.activeProfileID = Self.first
        settings(model)
        return model.itemOrder
    }

    @Test func aSpaceWhoseRowsDidNotChangeLaysOutNoRow() {
        let back = comeBack(to: Self.sections(Self.plain))
        #expect(back.order == fresh(Self.sections(Self.plain)))
        #expect(back.laidOut == 0, "\(back.laidOut) rows laid out for an order that did not change")
    }

    @Test func aNewTitleLaysOutNoRow() {
        var renamed = Self.row("four")
        renamed.title = "Agent step 2"
        let changed = Self.sections([.workspace(Self.row("one")), Self.group([Self.row("two"), Self.row("three")]), .workspace(renamed), .workspace(Self.row("five"))])
        let back = comeBack(to: changed)
        #expect(back.order == fresh(changed))
        #expect(back.laidOut == 0, "\(back.laidOut) rows laid out for one new title")
    }

    /// Every change that moves, adds, removes, pins or folds a row while the space is hidden.
    enum Change: String, CaseIterable, Sendable {
        case moved, closed, added, pinned, unpinned, intoGroup, outOfGroup, groupMoved, groupFolded, groupReordered, placeholder
    }

    @Test(arguments: Change.allCases) func aRowThatMovedWhileItsSpaceWasHiddenIsNumberedWhereItDraws(_ change: Change) {
        let (one, two, three, four, five) = (Self.row("one"), Self.row("two"), Self.row("three"), Self.row("four"), Self.row("five"))
        let group = Self.group([two, three])
        var start = Self.sections(Self.plain)
        let changed: [SidebarSection]
        switch change {
        case .moved: changed = Self.sections([.workspace(five), .workspace(one), group, .workspace(four)])
        case .closed: changed = Self.sections([.workspace(one), group, .workspace(five)])
        case .added: changed = Self.sections(Self.plain + [.workspace(Self.row("six"))])
        case .pinned: changed = Self.sections([.workspace(one), group, .workspace(four)], pinned: [five])
        case .unpinned:
            start = Self.sections([.workspace(one), group, .workspace(four)], pinned: [five])
            changed = Self.sections(Self.plain)
        case .intoGroup: changed = Self.sections([.workspace(one), Self.group([two, four, three]), .workspace(five)])
        case .outOfGroup: changed = Self.sections([.workspace(one), .workspace(two), Self.group([three]), .workspace(four), .workspace(five)])
        case .groupMoved: changed = Self.sections([.workspace(one), .workspace(four), .workspace(five), group])
        case .groupFolded: changed = Self.sections([.workspace(one), Self.group([two, three], collapsed: true), .workspace(four), .workspace(five)])
        case .groupReordered: changed = Self.sections([.workspace(one), Self.group([three, two]), .workspace(four), .workspace(five)])
        case .placeholder:
            var creating = four
            creating.rowState = .placeholder
            start = Self.sections([.workspace(one), group, .workspace(creating), .workspace(five)])
            changed = Self.sections(Self.plain)
        }
        let before = fresh(start), want = fresh(changed)
        #expect(before != want, "\(change): the change moves no number, so it shows nothing")
        #expect(comeBack(to: changed, from: start).order == want, "\(change)")
    }

    /// A workspace that turns Done leaves for the "Done (N)" row.
    @Test func aRowThatTurnedDoneWhileItsSpaceWasHiddenIsNoStop() {
        var done = Self.row("four")
        done.taskStatus = .done
        let changed = Self.sections([.workspace(Self.row("one")), Self.group([Self.row("two"), Self.row("three")]), .workspace(done), .workspace(Self.row("five"))])
        let folds: (SidebarModel) -> Void = { $0.foldsDone = true }
        #expect(comeBack(to: changed, folds).order == fresh(changed, folds))
    }

    @Test func aSettingChangedWhileTheOtherSpaceShowedCounts() {
        var done = Self.row("four")
        done.taskStatus = .done
        let rows = Self.sections([.workspace(Self.row("one")), .workspace(done), .workspace(Self.row("five"))])
        let model = SidebarModel(sections: rows)
        model.profiles = [SidebarProfile(id: Self.first, name: "A"), SidebarProfile(id: Self.second, name: "B")]
        model.activeProfileID = Self.first
        _ = model.itemOrder
        model.activeProfileID = Self.second
        model.sections = Self.sections([.workspace(Self.row("other"))])
        _ = model.itemOrder
        model.foldsDone = true
        model.activeProfileID = Self.first
        model.sections = rows
        #expect(model.itemOrder == fresh(rows) { $0.foldsDone = true })
    }
}
