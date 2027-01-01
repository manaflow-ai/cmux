import AppKit
import CmuxNextActions
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextAppCore
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import Foundation
import Testing

/// user, 2026-12-08: "if the group is collapsed everything in it should be hidden, no exceptions not even to the
/// active workspace". So the window can show a workspace whose group is folded, with no row for it. A person's New
/// Workspace from there joins that group under every `workspaces.newPlacement` (first in it, right after the
/// current one, or last), and a folded group draws no member: the press made a workspace and the sidebar showed
/// nothing for it. The group opens at the press, as it does for the group's own + (user, 2026-12-09: a new workspace
/// goes by the row the person is on). The command line's New Workspace leaves the group folded.
///
/// On the real daemon and the app's launch window. Each case prints one `NEW-FROM-FOLDED` line with its counts.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewWorkspaceFromFoldedGroupTests {
    /// The window on a member of a folded group of two: the launch app, the setting written for the app and its
    /// daemon, three loose workspaces of which two are grouped, the group's first member shown, the group folded.
    @MainActor private struct Folded {
        let launched: RapidWorkspaceCreateTests.Launched
        let controller: WindowController
        let group: GroupID
        /// The group's members in order; the window shows the first.
        let members: [String]

        var services: AppServices { launched.services }
        var model: SidebarModel { controller.sidebar.model }
        var isFolded: Bool? { model.group(group)?.isCollapsed }
        var listed: [String] { model.group(group)?.workspaces.map(\.id.rawValue) ?? [] }
        var drawn: [String] {
            controller.sidebar.container.sidebarView.list.displayed.rows.compactMap { if case let .workspace(id) = $0.key { id.rawValue } else { nil } }
        }
    }

    private static func folded(_ placement: NewWorkspacePlacement) async throws -> Folded {
        let launched = try await RapidWorkspaceCreateTests.launch(sessionEvents: true)
        let services = launched.services
        let url = launched.root.appendingPathComponent("cmux.json")
        try Data(#"{"workspaces":{"newPlacement":"\#(placement.rawValue)"}}"#.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        try #require(services.settings?.snapshot.newWorkspacePlacement == placement)
        let window = try #require(services.windows.active?.state.id)
        let controller = try #require(services.windows.controller(for: window))
        let model = controller.sidebar.model, list = controller.sidebar.container.sidebarView.list
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { services.sidebarDoc.store?.shown != nil }
        try #require(services.sidebarDoc.store?.shown != nil, "the same-tree daemon serves the sidebar document")
        func drawn() -> [String] { list.displayed.rows.compactMap { if case let .workspace(id) = $0.key { id.rawValue } else { nil } } }
        func settled(_ count: Int) -> Bool {
            services.windows.registry.members(of: window).count >= count && PendingWorkspaceRows.shared.rows(in: window).isEmpty && drawn().count >= count
        }
        let start = services.windows.registry.members(of: window).count
        for count in (start + 1)...(start + 3) {
            _ = services.registry.perform("newTab")
            await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { settled(count) }
        }
        let home = NewWorkspacePlacements.home(services.machines)
        let loose = drawn().filter { $0 != home }
        try #require(loose.count >= 3, "rows before grouping: \(drawn())")
        let picked = Array(loose.prefix(2))
        controller.sidebar.groupFlow.newGroup(of: picked.map(SidebarWorkspaceID.init), name: "folded", byUser: false)
        func holder() -> SidebarGroup? {
            let groups = model.sections.flatMap(\.nodes).compactMap { node -> SidebarGroup? in
                if case let .group(group) = node { group } else { nil }
            }
            return groups.first { group in picked.allSatisfy { id in group.workspaces.contains { $0.id.rawValue == id } } }
        }
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { holder() != nil }
        let group = try #require(holder(), "both workspaces in one group: \(drawn())")
        let members = group.workspaces.map(\.id.rawValue)
        // The window shows the group's first member, so the three placements give three different slots.
        services.windows.select(members[0], in: controller.state)
        controller.showWorkspace(requested: controller.state.workspaceID)
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { controller.state.workspaceID == members[0] && drawn().contains(members[0]) }
        try #require(controller.state.workspaceID == members[0], "the window shows the group's first member")
        // A click on the group's arrow: its header alone is left, the shown workspace's row too is gone.
        model.send(.toggleCollapse(.group(group.id)))
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { model.group(group.id)?.isCollapsed == true && !drawn().contains(members[0]) }
        try #require(model.group(group.id)?.isCollapsed == true, "the group folded")
        try #require(!drawn().contains(members[0]), "a folded group draws no member, the shown one neither: \(drawn())")
        // The press comes once the document holds the fixture's own fold: one still on its way lands after the press's
        // open and folds the group again, which is two writes racing (seen once on a loaded host), not this rule.
        let store = try #require(services.sidebarDoc.store)
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { store.isSettled && store.groupFolds[store.item(group: group.id)] == true }
        try #require(store.groupFolds[store.item(group: group.id)] == true, "the document holds the fixture's fold")
        return Folded(launched: launched, controller: controller, group: group.id, members: members)
    }

    /// The new workspace's place in the group by the setting, counted from the shown member (the group's first).
    private static func expectedIndex(_ placement: NewWorkspacePlacement) -> Int {
        switch placement {
        case .top: 0
        case .afterCurrent: 1
        case .bottom: 2
        }
    }

    @Test(arguments: [NewWorkspacePlacement.top, .afterCurrent, .bottom])
    func aPersonsNewWorkspaceFromAHiddenMemberOpensTheGroup(placement: NewWorkspacePlacement) async throws {
        let folded = try await Self.folded(placement)
        let window = folded.controller.state.id

        _ = folded.services.registry.perform("newTab", invocation: ActionInvocation(origin: .user))
        let atThePress = folded.isFolded
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) {
            folded.listed.count > folded.members.count && PendingWorkspaceRows.shared.rows(in: window).isEmpty
        }
        // A late reorder (the item's arrival, a placement echo) would draw within this; test-only wait.
        try? await Task.sleep(for: .seconds(1))
        let listed = folded.listed, drawn = folded.drawn, after = folded.isFolded
        await folded.launched.stop()

        let members = folded.members
        let created = listed.first { !members.contains($0) }
        let newAt = created.flatMap { listed.firstIndex(of: $0) }
        let drawnNew = created.map { drawn.contains($0) } ?? false
        print("NEW-FROM-FOLDED placement=\(placement.rawValue) foldedAtPress=\(atThePress == true ? 1 : 0) foldedAfter=\(after == true ? 1 : 0) "
            + "members=\(listed.count) newAt=\(newAt.map { "\($0)" } ?? "none") drawnNew=\(drawnNew ? 1 : 0) drawnMembers=\(members.filter { drawn.contains($0) }.count)")
        #expect(created != nil, "the new workspace did not join the group: \(listed)")
        #expect(newAt == Self.expectedIndex(placement), "members \(members) became \(listed)")
        #expect(atThePress == false, "the group was still folded at the press")
        #expect(after == false, "the group is folded after the create")
        #expect(drawnNew, "the sidebar draws no row for the new workspace: \(drawn)")
    }

    @Test func theCommandLinesNewWorkspaceLeavesTheGroupFolded() async throws {
        let folded = try await Self.folded(.top)
        let store = folded.services.daemon.store
        let before = store.workspaces.count

        _ = folded.services.registry.perform("newTab", invocation: ActionInvocation(origin: .cli))
        let atThePress = folded.isFolded
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { store.workspaces.count > before }
        try? await Task.sleep(for: .seconds(1))
        let drawn = folded.drawn
        let made = store.workspaces.count - before, after = folded.isFolded, drawnMembers = folded.members.filter { drawn.contains($0) }.count
        await folded.launched.stop()

        print("NEW-FROM-FOLDED origin=cli made=\(made) foldedAtPress=\(atThePress == true ? 1 : 0) foldedAfter=\(after == true ? 1 : 0) drawnMembers=\(drawnMembers)")
        #expect(made == 1, "the command line's New Workspace made \(made) workspaces")
        #expect(atThePress == true, "the command line's New Workspace opened the folded group at the press")
        #expect(after == true, "the command line's New Workspace opened the folded group")
        #expect(drawnMembers == 0, "a member of the folded group is drawn")
    }
}

/// The rule behind it, without a daemon: which creates open which folded groups. The rows are the reveal tests': group
/// Outer (folded, member o1) with its subgroup Inner (folded, member deep) among loose rows. Each case counts the
/// groups that are open after the create's one read of its place (`WorkspaceSpawn.placement`).
@MainActor struct NewWorkspaceOpensFoldedGroupsTests {
    private static func model() -> SidebarModel {
        SidebarModel(sections: SidebarRevealInSidebarTests.sections(), activeWorkspaceID: WorkspaceID("deep"))
    }

    private static func open(_ model: SidebarModel) -> [String] {
        ["outer", "inner"].filter { model.group(GroupID($0))?.isCollapsed == false }
    }

    @Test func theFoldedGroupsOverTheCurrentWorkspaceOpenAndNoOther() throws {
        let machine = try #require(Self.model().workspace(WorkspaceID("deep"))?.machineID)
        func opened(from current: String, on machine: MachineID) -> [String] {
            let model = Self.model()
            model.openGroups(forNewWorkspaceOn: machine, from: WorkspaceID(current))
            return Self.open(model)
        }
        #expect(opened(from: "deep", on: machine) == ["outer", "inner"], "a nested group opens with the group above it")
        #expect(opened(from: "o1", on: machine) == ["outer"], "the subgroup the workspace is not in stays folded")
        #expect(opened(from: "a1", on: machine).isEmpty, "a loose workspace opens nothing")
        #expect(opened(from: "gone", on: machine).isEmpty, "a workspace the sidebar does not list opens nothing")
        #expect(opened(from: "deep", on: MachineID("another-machine")).isEmpty, "a new workspace on another machine does not join the group")

        // An archived workspace keeps the place a new one had from it: its folded group stays folded.
        let archived = SidebarRevealInSidebarTests.group("kept", [SidebarRevealInSidebarTests.ws("old-member", archived: true)])
        let model = SidebarModel(sections: [CmuxNextSidebar.SidebarSection(kind: .machine(SidebarRevealInSidebarTests.local), nodes: [archived])],
                                 activeWorkspaceID: WorkspaceID("old-member"))
        model.openGroups(forNewWorkspaceOn: machine, from: WorkspaceID("old-member"))
        #expect(model.group(GroupID("kept"))?.isCollapsed == true, "an archived workspace's group stays folded")
    }

    @Test func onlyAPersonsOwnNewWorkspacePlacedFromTheCurrentOneOpensThem() throws {
        let machine = try #require(Self.model().workspace(WorkspaceID("deep"))?.machineID)
        func opened(_ spawn: WorkspaceSpawn, _ placement: NewWorkspacePlacement, window: String? = "w", on machine: MachineID?) -> Int {
            let model = Self.model()
            _ = spawn.placement(setting: NewWorkspaceDefaultSlot(placement: placement, current: "deep"), opening: "new", in: window,
                                tells: WindowCloseSelection(), on: machine, rows: model)
            return Self.open(model).count
        }
        let person = WorkspaceSpawn(newTabPage: true)
        var counts: [String] = []
        for placement in NewWorkspacePlacement.allCases {
            let count = opened(person, placement, on: machine)
            counts.append("\(placement.rawValue)=\(count)")
            #expect(count == 2, "a person's New Workspace under \(placement.rawValue) opens both groups over the current workspace")
        }
        var ownSlot = person; ownSlot.slot = .below("a1")
        var section = person; section.placesFromCurrent = false
        let copy = WorkspaceSpawn(cwd: "/tmp", name: "copy")
        let none = [
            ("ownSlot", opened(ownSlot, .top, on: machine)),
            ("sectionTop", opened(section, .top, on: machine)),
            ("copy", opened(copy, .afterCurrent, on: machine)),
            ("notConnected", opened(person, .top, on: nil)),
            ("noWindow", opened(person, .top, window: nil, on: machine)),
            ("commandLine", ActionRunScope.carrying(ActionRunScope(origin: .cli, allowsViewChange: true)) { opened(person, .top, on: machine) }),
            ("noViewChange", ActionRunScope.carrying(ActionRunScope(origin: .user, allowsViewChange: false)) { opened(person, .top, on: machine) }),
        ]
        print("NEW-OPENS-FOLDS person \(counts.joined(separator: " ")) other \(none.map { "\($0.0)=\($0.1)" }.joined(separator: " "))")
        for (name, count) in none { #expect(count == 0, "\(name) opened \(count) folded groups") }
        // The after-current setting still places a section's create after the current workspace, in its group.
        #expect(opened(section, .afterCurrent, on: machine) == 2)
    }

    /// Settings > General > Work style: Terminals. A person's own terminal workspace still opens folded groups
    /// over the current workspace under every `workspaces.newPlacement`, while automation leaves them folded.
    @Test func aPersonsTerminalWorkspaceOpensFoldedGroupsOverTheCurrentOne() throws {
        let machine = try #require(Self.model().workspace(WorkspaceID("deep"))?.machineID)
        var terminal = WorkspaceSpawn(newTabPage: false)
        terminal.personsTerminalWorkspace = true
        for placement in NewWorkspacePlacement.allCases {
            let model = Self.model()
            _ = terminal.placement(setting: NewWorkspaceDefaultSlot(placement: placement, current: "deep"), opening: "new", in: "w",
                                   tells: WindowCloseSelection(), on: machine, rows: model)
            #expect(Self.open(model) == ["outer", "inner"],
                    "a person's terminal workspace under \(placement.rawValue) must unfold both groups over the current workspace")
        }
        let cliModel = Self.model()
        ActionRunScope.carrying(ActionRunScope(origin: .cli, allowsViewChange: true)) {
            _ = terminal.placement(setting: NewWorkspaceDefaultSlot(placement: .top, current: "deep"), opening: "new", in: "w",
                                   tells: WindowCloseSelection(), on: machine, rows: cliModel)
        }
        #expect(Self.open(cliModel).isEmpty, "CLI creates must leave folded groups folded")
    }

    /// A member of a folded ARCHIVED group: a new workspace never joins an archived group (it goes beside it, and the
    /// group stays archived), so the press opens nothing, under every placement. The sidebar document marks an
    /// archived group and every row under it, which is what the rows here carry.
    @Test func aPersonsNewWorkspaceFromAMemberOfAFoldedArchivedGroupOpensNothing() throws {
        let machine = try #require(Self.model().workspace(WorkspaceID("deep"))?.machineID)
        let members = [SidebarRevealInSidebarTests.ws("m1", archived: true), SidebarRevealInSidebarTests.ws("m2", archived: true)]
        guard case .group(var kept) = SidebarRevealInSidebarTests.group("kept", members) else { return }
        kept.isArchived = true
        let sections = [CmuxNextSidebar.SidebarSection(kind: .machine(SidebarRevealInSidebarTests.local),
                                                       nodes: [.workspace(SidebarRevealInSidebarTests.ws("plain")), .group(kept)])]
        var opened: [String] = []
        for placement in NewWorkspacePlacement.allCases {
            let model = SidebarModel(sections: sections, activeWorkspaceID: WorkspaceID("m1"))
            #expect(model.group(GroupID("kept"))?.isCollapsed == true, "the fixture's group is folded")
            _ = WorkspaceSpawn(newTabPage: true).placement(setting: NewWorkspaceDefaultSlot(placement: placement, current: "m1"), opening: "new", in: "w",
                                                          tells: WindowCloseSelection(), on: machine, rows: model)
            let folded = model.group(GroupID("kept"))?.isCollapsed == true
            opened.append("\(placement.rawValue)=\(folded ? 0 : 1)")
            #expect(folded, "a person's New Workspace under \(placement.rawValue) opened a folded archived group")
        }
        print("NEW-OPENS-ARCHIVED-FOLDS \(opened.joined(separator: " "))")
    }
}
