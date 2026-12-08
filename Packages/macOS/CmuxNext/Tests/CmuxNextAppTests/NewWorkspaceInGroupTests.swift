@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextSettings
@testable import CmuxNextSidebar
import Testing

/// Leo 2026-10-20: "New" inside a group does not keep the new workspace in that group, right
/// below the one it was made from. Cmd-N, the sidebar's +, the palette, agent open and open session
/// place by `workspaces.newPlacement` (`NewWorkspaceDefaultSlot`); New Workspace Below and Duplicate
/// pass `.below(current)` themselves. With the default `top`, a new workspace made from `d` in group
/// `g1` (`c`, `d`, `e`) went to the top of the group, above `c`; it belongs right below `d`.
/// Lawrence 2026-10-28: a new workspace made inside a group goes to the TOP of that group by
/// default, like a new workspace goes to the top of the sidebar; `afterCurrent` ("After Current
/// Workspace" in Settings) keeps Leo's place right below the current one, and is the default again
/// since 2026-11-06 (`NewWorkspaceFromSelectionTests`).
@Suite struct NewWorkspaceInGroupTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    static let g1 = GroupID("g1")

    static func row(_ id: String) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID(id), title: id) }

    /// Loose `a`; group `g1` (`c`, `d`, `e`); loose `f`; the new workspace `n` where the daemon lists it, last.
    static func sections() -> [SidebarSection] {
        [SidebarSection(kind: .machine(machine), nodes: [
            .workspace(row("a")),
            .group(SidebarGroup(id: g1, name: "one", workspaces: [row("c"), row("d"), row("e")])),
            .workspace(row("f")),
            .workspace(row("n")),
        ])]
    }

    /// The section's loose rows and `g1`'s members after placing `n` by `placement`, made from `current`.
    static func placed(_ placement: NewWorkspacePlacement, from current: String) throws -> (loose: [String], group: [String]) {
        var sections = sections()
        let rule = NewWorkspaceDefaultSlot(placement: placement, current: current)
        let slot = try #require(rule.slot(for: "n", section: .machine(.local), in: sections, home: nil), "\(placement) from \(current) keeps the daemon's place")
        let position = try #require(slot.position(moving: ["n"], section: .machine(.local), in: sections))
        #expect(SidebarEdits.apply(.reorder([WorkspaceID("n")], to: position), to: &sections))
        var loose: [String] = [], group: [String] = []
        for node in sections[0].nodes {
            switch node {
            case let .workspace(workspace): loose.append(workspace.id.rawValue)
            case let .group(listed): group = listed.workspaces.map(\.id.rawValue)
            case .item: break
            }
        }
        return (loose, group)
    }

    @Test func topFromAGroupMemberGoesToTheTopOfThatGroup() throws {
        for current in ["c", "d", "e"] {
            let placed = try Self.placed(.top, from: current)
            #expect(placed.group == ["n", "c", "d", "e"], "top from \(current)")
            #expect(placed.loose == ["a", "f"], "top from \(current)")
        }
    }

    @Test func theDefaultPlacementPutsANewWorkspaceAtTheTopOfTheCurrentGroup() throws {
        let placed = try Self.placed(CmuxConfigSnapshot.newWorkspacePlacementDefault, from: "d")
        #expect(placed.group == ["n", "c", "d", "e"])
    }

    @Test func afterCurrentFromAGroupMemberGoesRightBelowItInThatGroup() throws {
        let placed = try Self.placed(.afterCurrent, from: "d")
        #expect(placed.group == ["c", "d", "n", "e"])
        #expect(placed.loose == ["a", "f"])
    }

    @Test func afterCurrentFromTheGroupsLastMemberStaysInTheGroup() throws {
        let placed = try Self.placed(.afterCurrent, from: "e")
        #expect(placed.group == ["c", "d", "e", "n"])
    }

    @Test func newFromALooseWorkspaceStillGoesToTheTop() throws {
        let placed = try Self.placed(.top, from: "f")
        #expect(placed.loose == ["n", "a", "f"])
        #expect(placed.group == ["c", "d", "e"])
    }

    /// The group's own + (and a double-click in its empty part) for `g1`, with the window on `current`.
    static func placedFromGroup(_ placement: NewWorkspacePlacement, current: String?) throws -> [String] {
        var sections = sections()
        let slot = NewWorkspaceDefaultSlot(placement: placement, current: current).slot(inGroup: g1, members: ["c", "d", "e"])
        let position = try #require(slot.position(moving: ["n"], section: .machine(.local), in: sections))
        #expect(SidebarEdits.apply(.reorder([WorkspaceID("n")], to: position), to: &sections))
        for case let .group(group) in sections[0].nodes { return group.workspaces.map(\.id.rawValue) }
        return []
    }

    @Test func theGroupsPlusPutsTheNewWorkspaceAtItsTopUnderTop() throws {
        for current in ["a", "d", nil] {
            #expect(try Self.placedFromGroup(.top, current: current) == ["n", "c", "d", "e"], "from \(current ?? "none")")
        }
    }

    @Test func theGroupsPlusFollowsAfterCurrentAndBottom() throws {
        #expect(try Self.placedFromGroup(.afterCurrent, current: "d") == ["c", "d", "n", "e"])
        #expect(try Self.placedFromGroup(.afterCurrent, current: "a") == ["c", "d", "e", "n"])
        #expect(try Self.placedFromGroup(.bottom, current: "d") == ["c", "d", "e", "n"])
    }

    @Test func bottomFromAGroupMemberIsTheGroupsLastSlot() throws {
        let placed = try Self.placed(.bottom, from: "c")
        #expect(placed.group == ["c", "d", "e", "n"])
    }

    // MARK: A pinned group (it lists in Pinned, not in its machine's list)

    static let pinned = SectionID.custom("sec_pinned")

    /// As the sidebar model lists a pinned group: `g1` (`c`, `d`, `e`) and the pinned workspace `p` in Pinned; loose
    /// `a`, `f` and the new `n` in the machine's list; group `g2` (`x`) in another machine's list.
    static func pinnedSections() -> [SidebarSection] {
        let other = SidebarMachine(id: MachineID("other"), name: "Other Mac", kind: .local)
        return [
            SidebarSection(kind: .custom(SidebarCustomSection(id: "sec_pinned")), nodes: [
                .workspace(row("p")),
                .group(SidebarGroup(id: g1, name: "one", workspaces: [row("c"), row("d"), row("e")])),
            ]),
            SidebarSection(kind: .machine(machine), nodes: [.workspace(row("a")), .workspace(row("f")), .workspace(row("n"))]),
            SidebarSection(kind: .machine(other), nodes: [.group(SidebarGroup(id: GroupID("g2"), name: "two", workspaces: [row("x")]))]),
        ]
    }

    static func resolved(_ slot: WorkspaceSlot) -> DropPosition? {
        slot.position(moving: ["n"], section: .machine(.local), in: pinnedSections())
    }

    /// The group's + used to resolve `top` to the machine list's first loose slot, and the workspace was made loose.
    @Test func theGroupsPlusResolvesInsideAPinnedGroup() {
        let members = ["c", "d", "e"]
        func slot(_ placement: NewWorkspacePlacement, _ current: String?) -> WorkspaceSlot {
            NewWorkspaceDefaultSlot(placement: placement, current: current).slot(inGroup: Self.g1, members: members)
        }
        #expect(Self.resolved(slot(.top, "a")) == DropPosition(section: Self.pinned, group: Self.g1, index: 0))
        #expect(Self.resolved(slot(.afterCurrent, "d")) == DropPosition(section: Self.pinned, group: Self.g1, index: 2))
        #expect(Self.resolved(slot(.afterCurrent, "a")) == DropPosition(section: Self.pinned, group: Self.g1, index: 3))
        #expect(Self.resolved(slot(.bottom, "a")) == DropPosition(section: Self.pinned, group: Self.g1, index: 3))
    }

    @Test func newFromAMemberOfAPinnedGroupStaysInThatGroup() throws {
        let sections = Self.pinnedSections()
        for (placement, index) in [(NewWorkspacePlacement.top, 0), (.afterCurrent, 2), (.bottom, 3)] {
            let slot = try #require(NewWorkspaceDefaultSlot(placement: placement, current: "d").slot(for: "n", section: .machine(.local), in: sections, home: nil))
            #expect(Self.resolved(slot) == DropPosition(section: Self.pinned, group: Self.g1, index: index), "\(placement)")
        }
    }

    /// Loose in Pinned, the new workspace would be pinned: a loose place stays in its own machine's list.
    @Test func aLoosePlaceNeverResolvesInPinned() {
        #expect(Self.resolved(.below("p")) == nil)
        #expect(Self.resolved(.above("p")) == nil)
        #expect(Self.resolved(.top(anchor: "p")) == DropPosition(section: .machine(.local), index: 0))
        #expect(Self.resolved(.bottom(anchor: "p")) == DropPosition(section: .machine(.local), index: 2))
    }

    /// A group holds one machine's workspaces: another machine's list is not searched.
    @Test func aGroupOfAnotherMachineIsNotAPlace() {
        #expect(Self.resolved(.endOfGroup(GroupID("g2"))) == nil)
        #expect(Self.resolved(.below("x")) == nil)
        #expect(Self.resolved(.top(anchor: "x")) == DropPosition(section: .machine(.local), index: 0))
    }
}
