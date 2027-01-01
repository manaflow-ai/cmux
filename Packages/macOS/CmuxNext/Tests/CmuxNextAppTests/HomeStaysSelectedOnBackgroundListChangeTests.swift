import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Home stays the window's workspace while another client creates or closes a workspace in the
/// background (a Chief's helper workspace, `cmux workspace create --empty`, `cmux workspace X close`).
/// Each such daemon delta runs a selection repair (`WindowManager.repairSelections`), which kept the
/// selection only when the window's space listed it. The store's Home is pinned to no space, so it is
/// listed only by the default one (and by none once pinned elsewhere): a window on any other space
/// jumped from Home to its first row on each delta, while a regular selection never moved. Home is no
/// row of a space (one Home for every space, spaces-overhaul-DESIGN.md rule 5): a repair keeps it.
@MainActor @Suite(.serialized, .closesItsWindows)
struct HomeStaysSelectedOnBackgroundListChangeTests {
    @Test func backgroundCreateAndCloseKeepHomeSelected() async throws {
        let keys = ["k0", "k1", "home"]
        let fixture = try await SidebarMultiViewWindowTests.Fixture(keys: keys, tree: Self.tree(keys))
        defer { fixture.close() }
        let windows = fixture.services.windows

        windows.show(workspaceID: "home", in: fixture.state, from: .thisWindow)
        fixture.controller.showWorkspace(requested: fixture.state.workspaceID)
        fixture.frame()
        try #require(fixture.state.workspaceID == "home", "the test needs Home selected, got \(fixture.state.workspaceID ?? "nil")")

        // A background create (no focus): the daemon lists one more workspace.
        fixture.services.machines.local.store.apply(snapshot: Self.tree(keys + ["k2"]))
        fixture.frame()
        #expect(fixture.state.workspaceID == "home", "a background create moved the window to \(fixture.state.workspaceID ?? "nil")")
        #expect(fixture.state.page == nil || fixture.state.page == .home, "a background create changed the page")

        // A background close of another workspace.
        fixture.services.machines.local.store.apply(snapshot: Self.tree(["k1", "home", "k2"]))
        fixture.frame()
        #expect(fixture.state.workspaceID == "home", "a background close moved the window to \(fixture.state.workspaceID ?? "nil")")
    }

    /// The window shows a space of its own (New Window gives one), whose workspaces were born there (pinned),
    /// and Home, which that space does not list. A background create, then a close, keep Home selected.
    @Test func homeOnASpaceThatDoesNotListItSurvivesBackgroundCreateAndClose() async throws {
        let fixture = try await SpaceFixture()
        defer { fixture.close() }
        let state = fixture.state
        state.enterProfile(SpaceFixture.work)
        fixture.services.windows.select("k2", in: state)
        // Home shown with no pin of it on the way: a relaunch restores the window's record (Work, Home), and a
        // pin's wait is the app's memory only.
        state.showWorkspace("home")
        fixture.services.windows.pinSelections = [:]
        #expect(WindowProfiles.visible(["home"], profile: SpaceFixture.work, machines: fixture.services.machines).isEmpty,
                "the test needs a space that does not list Home")

        // `cmux workspace create --empty` from a terminal: the daemon lists one more workspace, in no space's pin.
        fixture.store.apply(snapshot: SpaceFixture.tree(["k1", "k2", "k3", "home", "k4"]))
        fixture.services.windows.reconcileMembership()
        #expect(state.workspaceID == "home", "a background create moved the window to \(state.workspaceID ?? "nil")")
        #expect(state.profileID == SpaceFixture.work, "a background create changed the window's space")

        // `cmux workspace k4 close`, then a close of one of the window's own rows.
        fixture.store.apply(snapshot: SpaceFixture.tree(["k1", "k2", "k3", "home"]))
        fixture.services.windows.reconcileMembership()
        #expect(state.workspaceID == "home", "a background close moved the window to \(state.workspaceID ?? "nil")")
        fixture.store.apply(snapshot: SpaceFixture.tree(["k1", "k2", "home"]))
        fixture.services.windows.reconcileMembership()
        #expect(state.workspaceID == "home", "a background close of a row moved the window to \(state.workspaceID ?? "nil")")

        // A regular workspace that leaves still hands the selection on.
        fixture.services.windows.select("k2", in: state)
        fixture.store.apply(snapshot: SpaceFixture.tree(["k1", "home"]))
        fixture.services.windows.reconcileMembership()
        #expect(state.workspaceID != "k2", "a closed workspace stayed selected")
    }

    /// Home pinned to another space (a window there showed it while the switcher was hidden), and this
    /// window, on the default space, shows Home: a background create keeps it.
    @Test func homePinnedToAnotherSpaceSurvivesABackgroundCreate() async throws {
        let fixture = try await SpaceFixture(homePinned: true)
        defer { fixture.close() }
        let state = fixture.state
        #expect(state.profileID == .defaultProfile)
        state.showWorkspace("home")
        fixture.services.windows.pinSelections = [:]

        fixture.store.apply(snapshot: SpaceFixture.tree(["k1", "k2", "k3", "home", "k4"], homePinned: true))

        fixture.services.windows.reconcileMembership()
        #expect(state.workspaceID == "home", "a background create moved the window to \(state.workspaceID ?? "nil")")
    }

    /// `keys` as the fixture's tree, the one named `home` of kind `home`.
    static func tree(_ keys: [String]) -> DaemonTree {
        var tree = SidebarMultiViewWindowTests.Fixture.tree(keys)
        tree.workspaces = tree.workspaces.map { workspace in
            var workspace = workspace
            if workspace.key?.rawValue == "home" { workspace.kind = "home" }
            return workspace
        }
        return tree
    }

    /// A window over two spaces with the switcher hidden (the default): Default holds k1 (and Home, which no
    /// pin names), Work holds k2 and k3.
    @MainActor
    final class SpaceFixture {
        static let work = ProfileID(rawValue: "room-work")
        let services = AppServices(environment: AppEnvironment.current([:]))
        let controller: WindowController
        let settings: SettingsController
        let url: URL
        var store: DaemonStore { services.machines.local.store }
        var state: WindowState { controller.state }

        init(homePinned: Bool = false) async throws {
            _ = NSApplication.shared
            let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-home-focus-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appending(path: "cmux.json")
            try Data("{}".utf8).write(to: url)
            let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(),
                                              fileURL: url, managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            self.settings = settings
            services.settings = settings
            await settings.reload()

            let store = services.machines.local.store
            let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(
                #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-mixed-order-v1"]}"#.utf8))
            store.noteHandshake(identity)
            store.connectionState = .connected(identity)
            store.apply(snapshot: Self.tree(["k1", "k2", "k3", "home"], homePinned: homePinned))
            services.windows.ordersWindowsIn = false
            controller = try #require(services.windows.openWindow(workspaces: ["k1", "k2", "k3", "home"], frame: CGRect(x: 120, y: 120, width: 900, height: 600)))
            #expect(!services.windows.spacesShown)
        }

        func close() {
            controller.teardown()
            controller.window?.close()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }

        static func tree(_ keys: [String], homePinned: Bool = false) -> DaemonTree {
            var tree = DaemonTree(registryID: "s-local", workspaces: keys.enumerated().map { index, key in
                var workspace = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key), name: key, screens: [])
                if key == "home" { workspace.kind = "home" }
                return workspace
            })
            let pins = (["k2", "k3"] + (homePinned ? ["home"] : [])).filter(keys.contains)
            tree.personal = PersonalState(
                sessions: [SessionRecord(id: "s-local")],
                profiles: [ProfileSnapshot(id: .defaultProfile, name: "Default", index: 0), ProfileSnapshot(id: work, name: "Work", index: 1)],
                pins: pins.map { WorkspacePin(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: $0), profile: work) },
                workspaces: keys.enumerated().map { PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: $1), index: $0) })
            return tree
        }
    }
}
