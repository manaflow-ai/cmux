import CmuxNextBridge
import CmuxNextSettings
@testable import CmuxNextSidebar
import Testing

/// A new workspace never lands inside an archived group, and making one never brings the group back (user,
/// 2026-12-09, on a group that came back after a new workspace: "it incorrectly made the group itself unarchived").
/// The daemon's create keeps to that; these pin the app's half, `NewWorkspaceDefaultSlot`: with a member of an
/// archived group as the window's current workspace it names no slot in that group, so the move it sends after the
/// create (the sidebar document brings back an archived group that a live row is moved into) never goes there.
@Suite struct NewWorkspaceFromArchivedGroupTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    static let section = SectionID.machine(.local)
    static let live = GroupID("live"), old = GroupID("old")

    static func row(_ id: String, archived: Bool = false) -> SidebarWorkspace {
        var row = SidebarWorkspace(id: WorkspaceID(id), title: id)
        row.isArchived = archived
        return row
    }

    /// Loose `a`; group `live` (`b`); the new workspace `n` where the daemon lists it; loose `z`, archived; group
    /// `old` (`c`, `d`), archived: its members draw archived with it. Archived rows list after every other row.
    /// `nested`: `old` sits in `live` instead (a section lists a group, then its subgroups).
    static func sections(nested: Bool = false) -> [SidebarSection] {
        var archived = SidebarGroup(id: old, name: "old", workspaces: [row("c", archived: true), row("d", archived: true)])
        archived.isArchived = true
        if nested { (archived.parent, archived.depth) = (live, 1) }
        let open = SidebarNode.group(SidebarGroup(id: live, name: "live", workspaces: [row("b")]))
        let nodes: [SidebarNode] = nested
            ? [.workspace(row("a")), open, .group(archived), .workspace(row("n")), .workspace(row("z", archived: true))]
            : [.workspace(row("a")), open, .workspace(row("n")), .workspace(row("z", archived: true)), .group(archived)]
        return [SidebarSection(kind: .machine(machine), nodes: nodes)]
    }

    static func rule(_ placement: NewWorkspacePlacement, current: String, nested: Bool = false, gaps: Bool = false) -> NewWorkspaceDefaultSlot {
        NewWorkspaceDefaultSlot(placement: placement, current: current,
                                currentGaps: gaps ? NewWorkspaceDefaultSlot.gaps(around: current, in: sections(nested: nested)) : [])
    }

    static func slot(_ rule: NewWorkspaceDefaultSlot, nested: Bool = false) -> WorkspaceSlot? {
        rule.slot(for: "n", section: section, in: sections(nested: nested), home: nil)
    }

    static func move(_ rule: NewWorkspaceDefaultSlot, nested: Bool = false) -> WorkspaceSlot? {
        rule.move(for: "n", section: section, in: sections(nested: nested), home: nil)
    }

    /// Right above the list's archived rows (`z` then `old`): index 2 of `a`, `live`, `z`, `old`.
    static let besideOld = WorkspaceSlot.at(DropPosition(section: section, index: 2))

    @Test func topFromAMemberOfAnArchivedGroupIsTheListsTopAndSendsNoMove() {
        #expect(Self.slot(Self.rule(.top, current: "c")) == .top(anchor: nil))
        // The daemon's create put it there: no second write, and none into the group.
        #expect(Self.move(Self.rule(.top, current: "c")) == nil)
    }

    @Test func afterCurrentFromAMemberOfAnArchivedGroupIsBesideTheGroup() {
        #expect(Self.slot(Self.rule(.afterCurrent, current: "c")) == Self.besideOld)
        #expect(Self.move(Self.rule(.afterCurrent, current: "c")) == Self.besideOld)
        // The gaps around the current row, read at the press, are inside the group: no place either.
        #expect(Self.slot(Self.rule(.afterCurrent, current: "c", gaps: true)) == Self.besideOld)
    }

    @Test func bottomFromAMemberOfAnArchivedGroupKeepsTheDaemonsPlace() {
        #expect(Self.slot(Self.rule(.bottom, current: "d")) == nil)
        #expect(Self.move(Self.rule(.bottom, current: "d")) == nil)
    }

    /// Whatever the setting, the place the app would write is outside the archived group.
    @Test(arguments: NewWorkspacePlacement.allCases, [false, true])
    func noSlotResolvesInsideTheArchivedGroup(placement: NewWorkspacePlacement, nested: Bool) {
        let sections = Self.sections(nested: nested)
        for current in ["c", "d"] {
            let slot = Self.slot(Self.rule(placement, current: current, nested: nested, gaps: true), nested: nested)
            let position = slot?.position(moving: ["n"], section: Self.section, in: sections)
            #expect(position?.group != Self.old, "\(placement) from \(current), nested \(nested): \(String(describing: slot))")
        }
    }

    /// An archived group inside a group that is not: the setting applies in that group, as from its own +.
    @Test func fromAnArchivedSubgroupTheSettingAppliesInTheGroupAroundIt() {
        #expect(Self.slot(Self.rule(.top, current: "c", nested: true), nested: true) == .top(anchor: "b"))
        #expect(Self.slot(Self.rule(.afterCurrent, current: "c", nested: true), nested: true) == .endOfGroup(Self.live))
        #expect(Self.slot(Self.rule(.bottom, current: "c", nested: true), nested: true) == .endOfGroup(Self.live))
    }

    /// Controls: a member of a group that is not archived still keeps the new workspace in its group.
    @Test func aMemberOfALiveGroupStillKeepsTheNewWorkspaceInIt() {
        #expect(Self.slot(Self.rule(.top, current: "b")) == .top(anchor: "b"))
        #expect(Self.slot(Self.rule(.afterCurrent, current: "b")) == .below("b"))
        #expect(Self.slot(Self.rule(.bottom, current: "b")) == .bottom(anchor: "b"))
        // An archived loose row as the current one is no group: right below it, as before.
        #expect(Self.slot(Self.rule(.afterCurrent, current: "z")) == .below("z"))
    }
}
