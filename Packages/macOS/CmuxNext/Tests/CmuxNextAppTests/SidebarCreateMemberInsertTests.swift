import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Cmd-N from a row in a group draws the new workspace's row in that group at the press: the sections gain one member
/// of one group and the selection moves to it. The list laid every row out again and listed every row in its caches
/// again for that one row, so a create cost more the longer the list (CLAUDE.md: a change is O(changed items), never
/// O(session)). The member row now splices into the layout the list shows, as a loose row's does
/// (`SidebarCreateInsertScalingTests`); what the splice does not know lays the list out in full, as before.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarCreateMemberInsertTests {
    typealias Loose = SidebarCreateInsertScalingTests

    static let group = GroupID("cm-g")
    static let created = WorkspaceID("cm-new")

    static func member(_ index: Int, _ change: (inout SidebarWorkspace) -> Void = { _ in }) -> SidebarWorkspace {
        var ws = SidebarWorkspace(id: WorkspaceID("cm-\(index)"), title: "member \(index)")
        change(&ws)
        return ws
    }

    /// Three loose rows, a group of `members`, one loose row after it; the selection on the second loose row.
    static func make(_ members: [SidebarWorkspace], name: String = "group", foldsDone: Bool = false,
                     _ change: (inout SidebarGroup) -> Void = { _ in }) -> Loose.Harness {
        var made = SidebarGroup(id: Self.group, name: name, workspaces: members)
        change(&made)
        let after = SidebarWorkspace(id: WorkspaceID("cm-after"), title: "after")
        return Loose.make(3, extra: [.group(made), .workspace(after)], foldsDone: foldsDone)
    }

    /// The press's set: the create's row as member `index` of the group, the selection on it (as Cmd-N's redraw does in
    /// one turn). Returns the sidebar counters of that set and the render after it.
    @discardableResult
    static func insert(_ h: Loose.Harness, at index: Int, id: WorkspaceID = created, selects: Bool = true) -> [String: Int] {
        var nodes = h.model.sections[0].nodes
        for (at, node) in nodes.enumerated() {
            guard case var .group(listed) = node, listed.id == Self.group else { continue }
            listed.workspaces.insert(SidebarWorkspace(id: id, title: "new workspace", rowState: .creating), at: index)
            nodes[at] = .group(listed)
        }
        _ = SidebarPerfCounters.report(reset: true)
        h.model.setSections([SidebarSection(kind: h.model.sections[0].kind, nodes: nodes)])
        if selects { h.model.activeWorkspaceID = id }
        h.sidebar.renderNow()
        return SidebarPerfCounters.report(reset: true)
    }

    /// The seam: the rows laid out for one create stay the same as the group grows (the new row only), and no row
    /// cache is listed again.
    @Test func addingAMemberLaysOutOneRowAt15Or1500() {
        var laidOut: [Int: Int] = [:], cached: [Int: Int] = [:]
        for count in [15, 1_500] {
            let h = Self.make((0..<count).map { Self.member($0) })
            defer { h.window.close() }
            let counts = Self.insert(h, at: 1)
            laidOut[count] = counts["layout_rows"] ?? 0
            cached[count] = counts["row_cache_rows"] ?? 0
            let list = h.sidebar.list
            #expect(list.displayed.row(for: .workspace(Self.created)) != nil, "members \(count): the new row is not listed")
            #expect(list.rowViews[.workspace(Self.created)] != nil, "members \(count): the new row has no view")
            #expect(list.workspaces[Self.created]?.rowState == .creating)
            #expect(list.groups[Self.group]?.workspaces.count == count + 1, "members \(count): the list's group lacks the member")
            #expect(list.displayed == Loose.fullLayout(h), "members \(count): the shown layout is not the model's")
        }
        #expect(laidOut[15] == laidOut[1_500], "rows laid out per create grow with the group: \(laidOut)")
        #expect(laidOut[1_500] == 1, "rows laid out per create: \(laidOut)")
        #expect(cached[15] == 0 && cached[1_500] == 0, "row caches listed again per create: \(cached)")
    }

    /// The splice draws what a full layout draws wherever the member lands (first, in the middle, last), with the
    /// selection moving to it from a loose row or from a member, or staying where it was; and a second create right
    /// after the first (Cmd-N held) splices onto the spliced layout.
    @Test(arguments: [0, 3, 6])
    func aMemberAddShowsTheFullLayout(at index: Int) {
        for (selects, from) in [(true, "ci-1"), (true, "cm-2"), (false, "ci-1"), (false, "cm-2")] {
            let h = Self.make((0..<6).map { Self.member($0) })
            defer { h.window.close() }
            h.model.activeWorkspaceID = WorkspaceID(from)
            h.sidebar.renderNow()
            let list = h.sidebar.list
            let first = Self.insert(h, at: index, selects: selects)["layout_rows"] ?? 0
            #expect(first == 1, "member \(index), selects \(selects) from \(from): rows laid out \(first)")
            #expect(list.displayed.row(for: .workspace(Self.created)) != nil)
            #expect(list.displayed == Loose.fullLayout(h), "member \(index), selects \(selects) from \(from)")
            let second = Self.insert(h, at: index, id: WorkspaceID("cm-new-2"), selects: selects)["layout_rows"] ?? 0
            #expect(second == 1, "second member \(index), selects \(selects) from \(from): rows laid out \(second)")
            #expect(list.displayed == Loose.fullLayout(h), "second member \(index), selects \(selects) from \(from)")
        }
    }

    /// Members that do not draw at their place in the group's order (a Done one behind "Done (N)", an archived one at
    /// the group's end) stand beside the new row: wherever it lands, the list shows the full layout.
    @Test(arguments: [0, 1, 2, 3, 4, 5])
    func aMemberAddBesideFoldedAndArchivedMembersShowsTheFullLayout(at index: Int) {
        for open in [false, true] {
            let members = [Self.member(0), Self.member(1) { $0.taskStatus = .done }, Self.member(2) { $0.taskStatus = .done },
                           Self.member(3) { $0.isArchived = true }, Self.member(4)]
            let h = Self.make(members, foldsDone: true)
            defer { h.window.close() }
            let list = h.sidebar.list
            if open {
                list.openDoneFolds = [SidebarDoneFoldID(section: h.model.sections[0].id, group: Self.group)]
                list.reload(animated: false)
            }
            Self.insert(h, at: index)
            #expect(list.displayed.row(for: .workspace(Self.created)) != nil)
            #expect(list.displayed == Loose.fullLayout(h), "member \(index), Done fold open \(open)")
        }
    }

    /// What the splice does not know takes the whole layout, as before: a collapsed group (its header alone), a group
    /// with no member yet, and a group of one member named as the group (it draws no header until the second member).
    @Test func aMemberAddTheSpliceDoesNotKnowLaysOutInFull() {
        let cases: [(String, [SidebarWorkspace], String, Bool)] = [
            ("collapsed", (0..<4).map { Self.member($0) }, "group", true),
            ("empty", [], "group", false),
            ("one member named as the group", [SidebarWorkspace(id: WorkspaceID("cm-0"), title: "solo")], "solo", false),
        ]
        for (name, members, title, collapsed) in cases {
            let h = Self.make(members, name: title) { $0.isCollapsed = collapsed }
            defer { h.window.close() }
            let laidOut = Self.insert(h, at: 0)["layout_rows"] ?? 0
            let list = h.sidebar.list
            #expect(laidOut > 1, "\(name): rows laid out \(laidOut)")
            #expect(list.workspaces[Self.created] != nil, "\(name): the new row is not in the list's caches")
            #expect(list.displayed == Loose.fullLayout(h), "\(name): the shown layout is not the model's")
        }
    }
}
