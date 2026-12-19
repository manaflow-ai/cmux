import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The rows a window's rows pass NAMES when K workspaces change place in the sidebar document: a bound in K, not in
/// the size of the list or of the section they are in (large-session stress, `sidebar-reload-delta/pass-by-workspace`).
///
/// To name a row the pass asks its listing, makes its mapping and looks it up in the row feed. It did that for every
/// listed row at every run; with the sections kept (`SidebarKeptSections`) it did it for every row of each section
/// whose members changed. A finished turn moves its chat to the top of its section, so in a session whose chats take
/// turns each run named a whole section: a group of 1,000 for one move in it, and every loose row for one loose row
/// that moved to the top (the run of loose rows is known by its first member, so a new first member made it a new
/// section). Now a member the last pass listed stands as the feed holds its row (`SidebarRowFeed.standing`), in the
/// section it was in or another, and the pass names only the workspaces that came.
///
/// Counted by what the pass asks of its row source, with no counter in the app: each row the pass names is one call.
/// One line a step, at each size:
///
///     PASS-BY-WORKSPACE rows=N change=<name> changed=<K> doc_changed=<> rows_named=<> named_again=<> order_same=<> same=<> build=<>
///
/// `rows_named` is the pass that follows the change; `named_again` the pass after it, which must name none;
/// `order_same` compares the first pass's rows, by id and in order, with a pass that keeps nothing (a new feed, face
/// buffers that keep no section, no table); `same` compares the second pass's rows whole with that plain pass.
///
/// The fixture is `SidebarPassSectionsByChangeTests`' own: N workspaces, the first quarter loose and the rest in 8
/// groups, a sidebar document whose remote never answers, one window that lists them all.
@MainActor @Suite(.serialized, .timeLimit(.minutes(20)))
struct SidebarPassByWorkspaceTests {
    typealias Rig = SidebarPassSectionsByChangeTests
    nonisolated static let sizes = [200, 2_000]

    /// The ids `sections` list, in order.
    static func ids(_ sections: [CmuxNextSidebar.SidebarSection]) -> [String] {
        sections.flatMap(\.nodes).flatMap { node -> [String] in
            switch node {
            case let .workspace(row): return [row.id.rawValue]
            case let .group(group): return ["group " + group.id.rawValue] + group.workspaces.map(\.id.rawValue)
            case .item: return ["item"]
            }
        }
    }

    /// `change` moves `changed` workspaces in the document; then the pass that follows it, and one more. Answers the
    /// rows the first of the two named.
    private func step(_ fixture: Rig.Fixture, _ name: String, changed: Int, _ change: () -> Void) -> Int {
        let n = fixture.plan.keys.count
        let shown = fixture.document.shownChanges
        change()
        fixture.show()
        let first = fixture.feed.fill(fixture.pass())
        let named = fixture.named.keys.count
        fixture.frame()
        let second = fixture.feed.fill(fixture.pass())
        let again = fixture.named.keys.count
        fixture.frame()
        let plain = fixture.reference()
        let ordered = Self.ids(first) == Self.ids(plain)
        print("PASS-BY-WORKSPACE rows=\(n) change=\(name) changed=\(changed) doc_changed=\(fixture.document.shownChanges != shown)"
            + " rows_named=\(named) named_again=\(again) order_same=\(ordered) same=\(second == plain) build=\(Rig.build)")
        #expect(named <= changed, "rows \(n), \(name): \(changed) workspaces changed place and the pass named \(named) rows")
        #expect(again == 0, "rows \(n), \(name): the pass after the change's own pass named \(again) rows")
        #expect(ordered, "rows \(n), \(name): the change's own pass lists other rows, or another order, than a pass that keeps nothing")
        #expect(second == plain, "rows \(n), \(name): the keeping pass and a plain pass list different rows: \(Rig.difference(second, plain))")
        return named
    }

    @Test(arguments: sizes)
    func aPassNamesTheWorkspacesThatCameNotTheirSections(n: Int) async throws {
        let fixture = try await Rig.Fixture(n)
        defer { fixture.feed.reset() }
        let plan = fixture.plan
        try #require(fixture.services.sidebarDoc.isActive && fixture.services.sidebarDoc.store === fixture.document,
                     "fixture: the window's rows are not on the sidebar document")
        // The window's first pass names every row; the second is the steady state.
        var listed: [CmuxNextSidebar.SidebarSection] = []
        for _ in 0 ..< 2 {
            listed = fixture.feed.fill(fixture.pass())
            fixture.frame()
        }
        let shape = Rig.shape(listed)
        try #require(shape.top == plan.top && shape.groups == plan.groups && shape.top + shape.members == n,
                     "fixture: the pass lists \(shape) of \(n) workspaces (\(plan.top) loose, \(plan.groups) groups)")
        let groups = (0 ..< plan.groups).map { plan.members(of: $0) }
        try #require(groups.allSatisfy { $0.count > 2 } && plan.top > 2, "fixture: a group holds fewer than three members")
        let section = Rig.section

        _ = step(fixture, "none", changed: 0) {}

        // What a finished turn does to a grouped chat: its row goes to the top of its group.
        var moved = step(fixture, "member_to_top", changed: 1) {
            fixture.document.move(["w_\(groups[4][groups[4].count - 1])"], to: SidebarDocTarget(section: section, parent: "g_4", before: "w_\(groups[4][0])"), title: "move")
        }
        #expect(fixture.placed(4).first == groups[4][groups[4].count - 1],
                "the path under test did not run: group 4 starts with \(fixture.placed(4).first ?? "none") (\(moved) rows named)")

        // And to a loose one: the run of loose rows has a new first row, which is what the run was known by.
        moved = step(fixture, "loose_to_top", changed: 1) {
            fixture.document.move(["w_\(plan.keys[plan.top - 1])"], to: SidebarDocTarget(section: section, before: "w_\(plan.keys[0])"), title: "move")
        }
        let firstRow = Self.ids(fixture.feed.fill(fixture.pass())).first { $0 != "item" && !$0.hasPrefix("group ") }
        fixture.frame()
        #expect(firstRow == plan.keys[plan.top - 1],
                "the path under test did not run: the rows start with \(firstRow ?? "none"), not the loose row that moved (\(moved) rows named)")

        // A member goes to another group: two sections change, and the one row is in the feed already.
        _ = step(fixture, "member_to_other_group", changed: 1) {
            fixture.document.move(["w_\(groups[1][0])"], to: SidebarDocTarget(section: section, parent: "g_6", before: "w_\(groups[6][0])"), title: "move")
        }
        #expect(fixture.placed(6).first == groups[1][0], "the path under test did not run: group 6 starts with \(fixture.placed(6).first ?? "none")")

        // A member leaves its group for the loose rows.
        _ = step(fixture, "member_to_loose", changed: 1) {
            fixture.document.move(["w_\(groups[2][0])"], to: SidebarDocTarget(section: section, before: "w_\(plan.keys[0])"), title: "move")
        }
        #expect(!fixture.placed(2).contains(groups[2][0]), "the path under test did not run: group 2 still places the member that left")

        // Three turns finish between two passes: three groups change, three rows moved.
        _ = step(fixture, "three_members_to_tops", changed: 3) {
            for group in [3, 5, 7] {
                let members = groups[group]
                fixture.document.move(["w_\(members[members.count - 1])"], to: SidebarDocTarget(section: section, parent: "g_\(group)", before: "w_\(members[0])"), title: "move")
            }
        }
        #expect([3, 5, 7].allSatisfy { fixture.placed($0).first == groups[$0][groups[$0].count - 1] },
                "the path under test did not run: one of the groups 3, 5, 7 does not start with its member that moved")
    }
}
