import AppKit
import CmuxNextActions
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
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
