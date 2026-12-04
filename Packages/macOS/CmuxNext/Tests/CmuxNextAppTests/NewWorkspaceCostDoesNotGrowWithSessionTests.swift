import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import Foundation
import Testing

/// NEW WORKSPACE AT SCALE (bench of 2026-12-04): key to visible was 42 ms with the measured workspaces alone and 133 ms
/// in a session of 1,278 workspaces. The key's own turn read the whole session: the pin expectation woke every reader
/// of the room pins, the default name encoded every workspace's name, and the new row's slot copied every row of the
/// section. A New Workspace must cost the same in a session of 200 and of 1,200 workspaces.
///
/// Each size opens a whole window (`LargeSessionWindowFixture.withController(tree:keys:services:_:)`) and runs the key's
/// turn of New Workspace as `WorkspaceSpawner.start` runs it once the daemon is connected (the offline store of a test
/// has no connection, so the action stops before it): the placement rule and the spawn's row slot from it, the claim, the
/// pin expectation, the default name, the pending row and the create intent. It checks that
/// - the name is the next default number, and the name the op gives for the full list of names;
/// - the row shows right below the current workspace, once: `workspaces.newPlacement` is named `afterCurrent` here (the
///   default is `top`, which puts the row first, `NewWorkspacePlacementDefaultTests`), so the slot that reads the
///   current row's place runs;
/// - the pin lookup answers the new workspace's room and an old workspace's daemon pin, before and after the create ends;
/// - the create wakes as many observers in both sizes, and the pin expectation of a new key wakes none;
/// - the window's sidebar runs one pass (`SidebarModel.setSections`) for the create in both sizes: the pass of the
///   create's list write and a second redraw (as the forget runs it), which list the same rows, set nothing again;
/// - a tracked reader of one old workspace (`DaemonStore.workspace(id:)`) is not woken by the create, and a tracked
///   reader of the new workspace's id is woken once, when it comes.
@MainActor @Suite(.serialized)
struct NewWorkspaceCostDoesNotGrowWithSessionTests {
    static let sizes = [200, 1_200]
    static let session = "s-local"
    static let away = ProfileID(rawValue: "room-away")
    /// The old workspace the daemon pins to `away`.
    static let pinned = 3
    /// The `line` the tracked readers of one workspace id are made at, so their wakes are found by site.
    static let oldReaderSite: UInt = 900_001, newReaderSite: UInt = 900_002

    static func key(_ workspace: Int) -> String { "nw-ws-\(workspace)" }

    /// Every third workspace renamed, the others with their default name: the next default number is one past the count.
    static func name(_ workspace: Int) -> String { workspace.isMultiple(of: 3) ? "renamed \(workspace)" : "workspace-\(workspace)" }

    static func tree(_ count: Int) -> DaemonTree {
        let workspaces = (1...count).map { workspace -> WorkspaceSnapshot in
            let pane = PaneID(rawValue: UInt64(workspace))
            let tab = TabSnapshot(surface: SurfaceID(rawValue: UInt64(workspace)), title: "zsh")
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane), panes: [PaneSnapshot(id: pane, tabs: [tab])])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: key(workspace)),
                                     name: name(workspace), screens: [screen])
        }
        var tree = DaemonTree(registryID: session, workspaces: workspaces)
        tree.personal = PersonalState(
            sessions: [SessionRecord(id: session)],
            profiles: [ProfileSnapshot(id: .defaultProfile, name: "Default", index: 0), ProfileSnapshot(id: away, name: "Away", index: 1)],
            pins: [WorkspacePin(sessionID: session, workspaceKey: WorkspaceKey(rawValue: key(pinned)), profile: away)],
            workspaces: (1...count).map { PersonalWorkspace(sessionID: session, workspaceKey: WorkspaceKey(rawValue: key($0)), index: $0 - 1) })
        return tree
    }

    /// What one New Workspace did in a session of one size.
    struct Created {
        var name = ""
        /// The op's name for the full list of names (home left out), asked before the create.
        var fullListName = ""
        /// The window's sidebar rows (ids, in order) right after the key's turn and after the turns it queued.
        var rowsAtPress: [String] = []
        var rowsAfter: [String] = []
        var key = ""
        var wakes: [String: Int] = [:]
        var pinWakes = 0
        var newRoom: ProfileID?
        var oldRoom: ProfileID?
        var newRoomAfterEnd: ProfileID?
        var oldRoomAfterEnd: ProfileID?
        /// The window's sidebar passes (`SidebarModel.setSections`) the create ran, and the rows each walked.
        var sidebarSets = 0
        var rowsWalked = 0
        var total: Int { wakes.values.reduce(0, +) }
        /// Wakes of the tracked reader made at `line` (``oldReaderSite``, ``newReaderSite``).
        func wakes(at line: UInt) -> Int { wakes.filter { $0.key.hasSuffix(":\(line)") }.values.reduce(0, +) }
    }

    static func rows(_ controller: WindowController) -> [String] {
        controller.sidebar.model.sections.flatMap(\.workspaces).map(\.id.rawValue)
    }

    /// Settings that name `workspaces.newPlacement` `afterCurrent`.
    static func afterCurrentSettings() async throws -> SettingsController {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent("new-workspace-cost-\(UUID().uuidString).json")
        try Data(#"{"workspaces":{"newPlacement":"afterCurrent"}}"#.utf8).write(to: config)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: config,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return settings
    }

    /// Opens a window of `count` workspaces showing the first and runs one New Workspace in it.
    static func create(in count: Int) async throws -> Created {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.settings = try await afterCurrentSettings()
        try #require(services.settings?.snapshot.newWorkspacePlacement == .afterCurrent)
        let keys = (1...count).map(key)
        return try await LargeSessionWindowFixture.withController(tree: tree(count), keys: keys, services: services) { store, controller in
            services.windows.reconcileMembership() // as in the app: the first reconcile installs the store's list hook
            await LargeSessionWindowFixture.drainMain()
            try #require(controller.state.workspaceID == key(1), "fixture: the window shows \(controller.state.workspaceID ?? "nothing")")
            try #require(rows(controller).first == key(1), "fixture: the sidebar does not list the shown workspace first: \(rows(controller).prefix(3))")
            let windows = services.windows, window = controller.state.id, personal = store.personal
            let machine = CmuxNextSidebar.MachineID(services.machines.local.machineID)
            let workspaceKey = WorkspaceKey.generate(), made = ClientTransactionID.generate()
            let membership = { WindowProfiles.membership(services.machines) }
            var created = Created(key: workspaceKey.rawValue)
            // Tracked readers of one id each: an old workspace, and the new one before any store lists it.
            let old = key(2), new = workspaceKey.rawValue
            let readers = [
                Task { for await _ in ObservationStream({ store.workspace(id: old)?.id }, line: Self.oldReaderSite) {} },
                Task { for await _ in ObservationStream({ store.workspace(id: new)?.id }, line: Self.newReaderSite) {} },
            ]
            defer { readers.forEach { $0.cancel() } }
            await LargeSessionWindowFixture.drainMain()
            let setsBefore = controller.sidebar.rows.setMemo.sets, walkedBefore = SidebarPerfCounters.count(.rowsWalked)

            let wakes = ObservationWakes(), pinWakes = ObservationWakes()
            try ObservationWakes.$current.withValue(wakes) {
                // `WorkspaceSpawner.start`, in its order, from the placement rule to the create intent.
                let rule = NewWorkspacePlacements.rule(for: window, in: windows)
                let row = WorkspaceSpawn(newTabPage: true).placement(setting: rule).row // a plain Cmd-N's row slot
                windows.claimNew(workspaceID: workspaceKey.rawValue, window: window)
                ObservationWakes.$current.withValue(pinWakes) {
                    personal.expectPin(session: session, key: workspaceKey, room: .defaultProfile)
                }
                let reserved = PendingWorkspaceRows.shared.reservedNames(on: machine) { services.workspace(id: $0) != nil }
                created.fullListName = SidebarMapping.defaultWorkspaceName(
                    existing: store.workspaces.filter { $0.kind != SidebarMapping.homeKind }.map(\.name), reserved: reserved)
                created.name = SidebarMapping.nextWorkspaceName(in: store, reserved: reserved)
                PendingWorkspaceRows.shared.add(creating: workspaceKey.rawValue, window: window, machine: machine, name: created.name,
                                                opensPage: true, slot: nil, byDefault: row)
                let first = ProvisionalTab().terminal(TerminalID.generate(), cwd: nil)
                store.intend(.createWorkspace(provisional: ProvisionalWorkspace(key: workspaceKey, name: created.name, tab: first), index: nil),
                             transaction: made)
                // The redraw the create's forget runs once the window lists its workspace in the row's place (the offline
                // store never confirms the create, so it runs here as `PendingWorkspaceRows.forget` runs it): same rows.
                PendingWorkspaceRows.shared.redraws.run()
                created.rowsAtPress = rows(controller)
                try #require(store.workspace(id: workspaceKey.rawValue) != nil, "fixture: the create intent listed no stand-in workspace")
            }
            await ObservationWakes.$current.withValue(wakes) { await LargeSessionWindowFixture.drainMain() }
            created.rowsAfter = rows(controller)
            created.sidebarSets = controller.sidebar.rows.setMemo.sets - setsBefore
            created.rowsWalked = SidebarPerfCounters.count(.rowsWalked) - walkedBefore
            created.wakes = wakes.bySite
            created.pinWakes = pinWakes.count
            created.newRoom = membership()?.pinned(.init(session: session, key: workspaceKey.rawValue))
            created.oldRoom = membership()?.pinned(.init(session: session, key: key(pinned)))

            // The create ends without the workspace (as a refused create does): its row, stand-in and expectation go.
            store.rejectIntent(made)
            _ = windows.createFailed(workspaceKey.rawValue, DaemonError.notConnected)
            await LargeSessionWindowFixture.drainMain()
            created.newRoomAfterEnd = membership()?.pinned(.init(session: session, key: workspaceKey.rawValue))
            created.oldRoomAfterEnd = membership()?.pinned(.init(session: session, key: key(pinned)))
            return created
        }
    }

    @Test(.timeLimit(.minutes(10)))
    func aNewWorkspaceCostsTheSameInSessionsOf200And1200Workspaces() async throws {
        var bySize: [Int: Created] = [:]
        for count in Self.sizes { bySize[count] = try await Self.create(in: count) }
        for count in Self.sizes {
            let created = try #require(bySize[count])
            for site in created.wakes.keys.sorted() { print("NewWorkspace \(count): wakes \(site): \(created.wakes[site] ?? 0)") }
            print("NewWorkspace \(count): wakes total \(created.total), pin expectation wakes \(created.pinWakes)")

            #expect(created.name == "workspace-\(count + 1)", "\(count): the new workspace is named \(created.name)")
            #expect(created.name == created.fullListName, "\(count): \(created.name), but the full list of names gives \(created.fullListName)")

            for (moment, rows) in [("at the press", created.rowsAtPress), ("after the turns it queued", created.rowsAfter)] {
                #expect(rows.filter { $0 == created.key }.count == 1, "\(count) \(moment): the new row is listed \(rows.filter { $0 == created.key }.count) times")
                #expect(Array(rows.prefix(3)) == [Self.key(1), created.key, Self.key(2)],
                        "\(count) \(moment): the new row is not right below the current workspace: \(rows.prefix(3))")
            }

            print("NewWorkspace \(count): sidebar passes \(created.sidebarSets), rows walked \(created.rowsWalked)")
            #expect(created.sidebarSets == 1, "\(count): the create ran \(created.sidebarSets) sidebar passes (setSections), not 1")
            #expect(created.wakes(at: Self.oldReaderSite) == 0,
                    "\(count): the create woke a reader of old workspace \(Self.key(2)) \(created.wakes(at: Self.oldReaderSite)) times")
            #expect(created.wakes(at: Self.newReaderSite) == 1,
                    "\(count): the reader of the new workspace's id woke \(created.wakes(at: Self.newReaderSite)) times, not once")
            #expect(created.pinWakes == 0, "\(count): the pin expectation of a new key woke \(created.pinWakes) observers")
            #expect(created.newRoom == .defaultProfile, "\(count): the new workspace reads as in \(created.newRoom?.rawValue ?? "no room")")
            #expect(created.oldRoom == Self.away, "\(count): the pinned old workspace reads as in \(created.oldRoom?.rawValue ?? "no room")")
            #expect(created.newRoomAfterEnd == nil, "\(count): the ended create's workspace still reads as pinned")
            #expect(created.oldRoomAfterEnd == Self.away, "\(count): the pinned old workspace lost its pin")
        }
        let small = try #require(bySize[Self.sizes[0]]), large = try #require(bySize[Self.sizes[1]])
        let grew = large.wakes.filter { $0.value > small.wakes[$0.key, default: 0] }
            .sorted { $0.value - small.wakes[$0.key, default: 0] > $1.value - small.wakes[$1.key, default: 0] }
            .map { "\($0.key) \(small.wakes[$0.key, default: 0]) -> \($0.value)" }
        #expect(small.total > 0, "fixture: the create woke no observer (the counter is not wired)")
        #expect(large.total == small.total, "New Workspace woke \(small.total) observers at \(Self.sizes[0]) workspaces and \(large.total) at \(Self.sizes[1]); grew: \(grew)")
    }

    /// One session's names for the default name check: `Home:` names the home workspace (its kind).
    nonisolated struct NameCase: Sendable, CustomTestStringConvertible {
        var names: [String]
        var reserved: [String]
        var expected: String
        var testDescription: String { "\(names.count) names, reserved \(reserved): \(expected)" }
    }

    nonisolated static let nameCases: [NameCase] = [
        NameCase(names: ["workspace-1", "workspace-7", "workspace-3"], reserved: [], expected: "workspace-8"),
        NameCase(names: ["a", "b", "c", "d", "workspace-2"], reserved: [], expected: "workspace-6"),
        NameCase(names: ["Home:workspace-50", "workspace-1", "x"], reserved: [], expected: "workspace-3"),
        NameCase(names: ["a", "renamed", "x", "", "_", "workspace-2"], reserved: ["workspace-9", "renamed", "", "a"], expected: "workspace-10"),
        NameCase(names: ["a", "renamed", "x", "", "_", "workspace-2"], reserved: ["renamed", "", "_", "a"], expected: "workspace-7"),
        NameCase(names: ["workspace-3", "b"], reserved: ["workspace-4", "workspace-4"], expected: "workspace-5"),
        NameCase(names: ["workspace-03", "workspace-", "workspace-x2", "workspace-2"], reserved: ["fresh"], expected: "workspace-6"),
        NameCase(names: (1...300).map { "Terminal \($0 % 7)" } + ["workspace-12"], reserved: ["Terminal 3", "workspace-200"], expected: "workspace-303"),
    ]

    /// The default name sends only part of each name (`SidebarMapping.nextWorkspaceName`): it must be the op's answer for
    /// the full list of names in every session: numbering gaps, renamed workspaces, a home workspace, reserved names
    /// (default ones, renamed ones a workspace has, the empty name, the same name twice).
    @Test(arguments: nameCases)
    func theDefaultNameIsTheFullListsName(_ session: NameCase) {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: session.names.enumerated().map { index, listed in
            let home = listed.hasPrefix("Home:")
            var snapshot = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: "name-\(index)"),
                                             name: home ? String(listed.dropFirst(5)) : listed, screens: [])
            if home { snapshot.kind = SidebarMapping.homeKind }
            return snapshot
        }))
        let full = SidebarMapping.defaultWorkspaceName(
            existing: store.workspaces.filter { $0.kind != SidebarMapping.homeKind }.map(\.name), reserved: session.reserved)
        let sent = SidebarMapping.nextWorkspaceName(in: store, reserved: session.reserved)
        #expect(sent == full, "\(session.testDescription): sent \(sent), the full list gives \(full)")
        #expect(sent == session.expected, "\(session.testDescription): sent \(sent)")
    }
}
