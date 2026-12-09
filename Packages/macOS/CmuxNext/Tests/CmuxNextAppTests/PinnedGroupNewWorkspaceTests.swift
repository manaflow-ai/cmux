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

/// A new workspace made in a pinned group, on the real daemon and the app's launch window. A recording of
/// 2026-12-07 shows the header's + of a pinned group three times: the new row draws in the group at the press, then
/// leaves it and stays loose at the top of the list. A group pinned on the sidebar document lists in Pinned, not in
/// its machine's list, and the new workspace's slot was looked up in the machine's list alone: under `top` it
/// resolved to that list's first loose slot, and the workspace was placed there. Cmd-N from a member of a pinned
/// group lost the group the same way.
@MainActor @Suite(.serialized, .timeLimit(.minutes(8)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct PinnedGroupNewWorkspaceTests {
    private typealias Launched = RapidWorkspaceCreateTests.Launched

    /// A launched app whose window lists a pinned group of two workspaces and one loose workspace.
    private struct Scene {
        let launched: Launched
        let window: String
        let controller: WindowController
        let personal: WorkspaceGroupID
        /// The id the sidebar lists the group under (its document item).
        let shown: CmuxNextSidebar.GroupID
        /// The group's workspaces, in the order the sidebar lists them.
        let members: [String]
        let loose: String

        var services: AppServices { launched.services }
        var sidebar: SidebarModel { controller.sidebar.model }
        /// The group's workspace rows as the sidebar lists them now.
        var listed: [String] { sidebar.group(shown)?.workspaces.map(\.id.rawValue) ?? [] }
        /// Nothing of a create is still on its way: no stand-in row, no slot waiting, no workspace the daemon lacks.
        var settled: Bool {
            PendingWorkspaceRows.shared.rows(in: window).isEmpty && services.windows.pendingPlacements.isEmpty
                && !services.daemon.store.workspaces.contains(where: \.isProvisional)
        }

        /// The group the daemon's document holds workspace `id` in.
        func documentGroup(of id: String) -> String? {
            services.sidebarDoc.item(workspace: id).flatMap { services.sidebarDoc.store?.records.items[$0]?.parent }
        }

        /// Pinned in the document, in the window's sidebar and in the personal group.
        var pinned: [Bool?] {
            [services.sidebarDoc.store?.records.isPinned(group: shown.rawValue), sidebar.group(shown)?.isPinned,
             services.machines.local.store.personal.group(personal)?.pinned]
        }

        func select(_ id: String) {
            services.windows.select(id, in: controller.state)
            controller.showWorkspace(requested: controller.state.workspaceID)
        }
    }

    private static func wait(_ limit: Duration = .seconds(30), until done: () -> Bool) async {
        await RapidWorkspaceCreateTests.wait(within: limit, until: done)
    }

    /// `workspaces.newPlacement` for the app and its daemon (`RapidWorkspaceCreateTests.launch`'s config file).
    private static func place(_ placement: NewWorkspacePlacement, _ launched: Launched) async throws {
        let url = launched.root.appendingPathComponent("cmux.json")
        try Data(#"{"workspaces":{"newPlacement":"\#(placement.rawValue)"}}"#.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        launched.services.settings = settings
        try #require(launched.services.settings?.snapshot.newWorkspacePlacement == placement)
    }

    /// The launch workspace and a second one in a group, the group pinned, and a third workspace loose.
    private static func scene(_ placement: NewWorkspacePlacement, _ launched: Launched) async throws -> Scene {
        let services = launched.services, store = services.daemon.store, personal = services.machines.local.store.personal
        try await place(placement, launched)
        await wait(until: { personal.isLoaded })
        let window = try #require(services.windows.active?.state.id)
        let controller = try #require(services.windows.controller(for: window))
        let sidebar = controller.sidebar.model
        let first = try #require(store.workspaces.first?.id, "no launch workspace")
        func quiet() -> Bool {
            PendingWorkspaceRows.shared.rows(in: window).isEmpty && services.windows.pendingPlacements.isEmpty
                && !store.workspaces.contains(where: \.isProvisional)
        }
        var made: [String] = []
        for name in ["member", "loose"] {
            let known = Set(store.workspaces.map(\.id))
            _ = services.registry.perform("newTab", invocation: ActionInvocation(arguments: ["name": .string(name)]))
            await wait(until: { quiet() && store.workspaces.contains { !known.contains($0.id) } })
            made.append(try #require(store.workspaces.first { !known.contains($0.id) }?.id, "no workspace \(name)"))
        }
        let member = made[0], loose = made[1]

        _ = services.registry.perform("newWorkspaceGroup", invocation: ActionInvocation(
            target: ActionTargetRef(kind: .workspace, id: first), arguments: ["name": .string("pinned-group")], origin: .cli))
        func shown() -> CmuxNextSidebar.GroupID? {
            guard let group = personal.groups.first(where: { $0.name == "pinned-group" }) else { return nil }
            let id = sidebar.groupID(personal: group.id.rawValue)
            guard sidebar.group(id) != nil, let doc = services.sidebarDoc.store, doc.isActive, doc.records.items[id.rawValue]?.body.isGroup == true else { return nil }
            return id
        }
        await wait(until: { shown() != nil })
        let group = try #require(personal.groups.first { $0.name == "pinned-group" }, "no personal group")
        let header = try #require(shown(), "the sidebar document does not list the group")
        #expect(services.registry.perform("moveWorkspaceToGroup", invocation: ActionInvocation(
            target: ActionTargetRef(kind: .workspace, id: member),
            arguments: ["group": .target(ActionTargetRef(kind: .workspaceGroup, id: group.id.rawValue))], origin: .user)))
        var scene = Scene(launched: launched, window: window, controller: controller, personal: group.id, shown: header, members: [], loose: loose)
        await wait(until: { Set(scene.listed) == [first, member] && scene.documentGroup(of: member) == header.rawValue })
        try #require(Set(scene.listed) == [first, member], "the group lists \(scene.listed)")

        #expect(services.registry.perform("workspaceGroup.togglePin", invocation: ActionInvocation(
            target: ActionTargetRef(kind: .workspaceGroup, id: header.rawValue), arguments: ["pinned": .bool(true)], origin: .user)))
        await wait(until: { scene.pinned == [true, true, true] && scene.listed.count == 2 })
        try #require(scene.pinned == [true, true, true], "[document, sidebar, personal] pinned = \(scene.pinned)")
        // The shape the bug needs: the pinned group lists outside its machine's list.
        let at = try #require(SidebarEdits.locateGroup(header, in: sidebar.sections), "the sidebar lists no pinned group")
        try #require(sidebar.sections[at.section].machine == nil, "the pinned group still lists in its machine's list")
        scene = Scene(launched: launched, window: window, controller: controller, personal: group.id, shown: header, members: scene.listed, loose: loose)
        try #require(scene.members.count == 2 && scene.settled)
        return scene
    }

    /// Runs `press` on the scene and returns the workspace it made once the daemon's document places it in the
    /// group (or the wait ran out), with what the sidebar and the document hold a moment later.
    private static func create(_ scene: Scene, _ press: (Scene) -> Bool) async throws -> (id: String, listed: [String], group: String?, pinned: [Bool?]) {
        let store = scene.services.daemon.store
        let known = Set(store.workspaces.map(\.id))
        #expect(press(scene), "the action was refused")
        func created() -> String? { store.workspaces.first { !known.contains($0.id) }?.id }
        await wait(until: { created().map { scene.settled && scene.documentGroup(of: $0) == scene.shown.rawValue } ?? false })
        // The recording's row left the group about a second after it drew there: what holds after that.
        try? await Task.sleep(for: .seconds(2))
        let id = try #require(created(), "no workspace was made")
        return (id, scene.listed, scene.documentGroup(of: id), scene.pinned)
    }

    private static func withScene(_ placement: NewWorkspacePlacement, _ body: (Scene) async throws -> Void) async throws {
        let launched = try await RapidWorkspaceCreateTests.launch(sessionEvents: true)
        do {
            try await body(try await scene(placement, launched))
        } catch {
            await launched.stop()
            throw error
        }
        await launched.stop()
    }

    /// The header's + (and its menu, the CLI, MCP) with a loose workspace current, as recorded: the new workspace is
    /// in the pinned group, first under `top`, else last.
    @Test(arguments: NewWorkspacePlacement.allCases)
    func newWorkspaceInGroupOnAPinnedGroupStaysInIt(_ placement: NewWorkspacePlacement) async throws {
        try await Self.withScene(placement) { scene in
            scene.select(scene.loose)
            let made = try await Self.create(scene) { scene in
                scene.services.registry.perform("workspaceGroup.newWorkspace", invocation: ActionInvocation(
                    target: ActionTargetRef(kind: .workspaceGroup, id: scene.personal.rawValue), origin: .user))
            }
            let expected = placement == .top ? [made.id] + scene.members : scene.members + [made.id]
            #expect(made.group == scene.shown.rawValue, "\(placement): the document holds the new workspace in \(made.group ?? "no group")")
            #expect(made.listed == expected, "\(placement): the pinned group lists \(made.listed), not \(expected)")
            #expect(made.pinned == [true, true, true], "\(placement): the group is no longer pinned: \(made.pinned)")
        }
    }

    /// Cmd-N from the first member of a pinned group keeps the new workspace in that group, as from a group in the
    /// machine's list: first under `top`, right below the member under `afterCurrent`, last under `bottom`.
    @Test(arguments: NewWorkspacePlacement.allCases)
    func cmdNFromAMemberOfAPinnedGroupStaysInIt(_ placement: NewWorkspacePlacement) async throws {
        try await Self.withScene(placement) { scene in
            scene.select(scene.members[0])
            let made = try await Self.create(scene) { scene in
                scene.services.registry.perform("newTab", invocation: ActionInvocation(origin: .user))
            }
            let expected: [String] = switch placement {
            case .top: [made.id] + scene.members
            case .afterCurrent: [scene.members[0], made.id, scene.members[1]]
            case .bottom: scene.members + [made.id]
            }
            #expect(made.group == scene.shown.rawValue, "\(placement): the document holds the new workspace in \(made.group ?? "no group")")
            #expect(made.listed == expected, "\(placement): the pinned group lists \(made.listed), not \(expected)")
            #expect(made.pinned == [true, true, true], "\(placement): the group is no longer pinned: \(made.pinned)")
        }
    }
}
