import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextPalette
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Observation
import Testing

/// Lawrence 2026-12-03: "let's decouple spaces from windows. each window should have its own space. should not show
/// spaces UI in sidebar by default. only way user can discover spaces is via cmd shift p new space". Each window lists
/// its own workspaces and its own spaces: a switch in one window never changes another, Next Space walks only the
/// window's spaces, and a relaunch brings each window back on its space with the same spaces. Before, every open
/// window on one space listed each other's workspaces (ffa55f04c3c2, #44275) and every window listed every space.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SpacesPerWindowTests {
    static let work = ProfileID(rawValue: "room-work"), play = ProfileID(rawValue: "room-play")
    static let home = ProfileID.defaultProfile.rawValue

    /// Window A holds a1 (Default) and a2 (Work); window B holds b1 (Default) and b2 (Play). c1 (Default) is in no window.
    @Test func twoWindowsSwitchSpacesIndependently() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let windows = fixture.services.windows, a = fixture.a.state, b = fixture.b.state
        #expect(fixture.bar(a) == [Self.home, Self.work.rawValue], "window A's space bar lists \(fixture.bar(a))")
        #expect(fixture.bar(b) == [Self.home, Self.play.rawValue], "window B's space bar lists \(fixture.bar(b))")

        windows.switchProfile(Self.work, in: a)
        #expect(a.profileID == Self.work && a.workspaceID == "a2")
        #expect(b.profileID == .defaultProfile, "window B moved to \(b.profileID.rawValue)")
        #expect(b.workspaceID == "b1", "window B's selection changed to \(b.workspaceID ?? "nil")")
        #expect(fixture.shown(b) == ["b1"], "window B's sidebar changed: \(fixture.shown(b))")

        // Two windows on the default space list only their own workspaces, never each other's as guests.
        windows.switchProfile(.defaultProfile, in: a)
        #expect(Set(windows.registry.members(of: a.id)) == ["a1", "a2"], "window A lists \(windows.registry.members(of: a.id))")
        #expect(Set(windows.registry.members(of: b.id)) == ["b1", "b2"], "window B lists \(windows.registry.members(of: b.id))")

        // Next Space walks only the window's own spaces: B goes to Play, never to A's Work, and A stays where it is.
        windows.switchProfile(Self.work, in: a)
        #expect(windows.stepProfile(by: 1, in: b))
        #expect(b.profileID == Self.play && b.workspaceID == "b2", "Next Space took window B to \(b.profileID.rawValue)")
        #expect(!windows.stepProfile(by: 1, in: b), "Next Space went past window B's last space")
        #expect(a.profileID == Self.work && a.workspaceID == "a2", "window B's Next Space changed window A")
    }

    /// The sidebar shows no space UI by default, also with two spaces in the window; Show Spaces shows the strip only in a
    /// window with a second space of its own. No menu offers New Space.
    @Test func theSidebarShowsNoSpacesByDefault() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let windows = fixture.services.windows, a = fixture.a
        #expect(!windows.spacesShown, "Show Spaces is on by default")
        #expect(try await fixture.stripHidden(a), "window A's sidebar shows the space strip by default")
        let window = try #require(MainMenuPlacementTests.topMenu(.window, in: MainMenu.make(registry: fixture.services.registry)))
        window.update()
        let rows = Set(window.items.filter { !$0.isHidden }.compactMap { $0.representedObject as? String })
        #expect(!rows.contains("space.new") && !rows.contains("space.newIncognito"), "the Window menu offers a space: \(rows.sorted())")
        let listed = Set(RegistryPaletteProvider(registry: fixture.services.registry).makeItems().compactMap(\.actionID))
        #expect(listed.contains("space.new"), "the palette lost New Space")

        // Show Spaces: the strip in the window with two spaces; a window with one space shows none.
        try await fixture.write(#"{"sidebar":{"showSpaces":true}}"#)
        #expect(!(try await fixture.stripHidden(a)), "two spaces in window A and Show Spaces on, still no strip")
        let c = try #require(windows.openWindow(workspaces: ["c1"], frame: CGRect(x: 160, y: 160, width: 900, height: 600)))
        defer { c.teardown(); c.window?.close() }
        #expect(fixture.bar(c.state) == [Self.home])
        #expect(try await fixture.stripHidden(c), "a window with one space shows the space strip")
    }

    /// The first window of a fresh install holds only its Home in Default; after New Space it is on the new space and
    /// its Home keeps Default its own, so Previous Space goes back (the fleet before/after run of 2026-12-03 showed the
    /// window with one space: the Home counted for none).
    @Test func aWindowsHomeKeepsDefaultItsOwn() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let windows = fixture.services.windows
        try #require(fixture.services.machines.local.store.workspaces.first { $0.key?.rawValue == "c1" }).kind = "home"
        let c = try #require(windows.openWindow(workspaces: ["c1"], frame: CGRect(x: 160, y: 160, width: 900, height: 600)))
        defer { c.teardown(); c.window?.close() }
        c.state.profileID = Self.work
        #expect(fixture.bar(c.state) == [Self.home, Self.work.rawValue], "a window with its Home and the Work space lists \(fixture.bar(c.state))")
        #expect(windows.stepProfile(by: -1, in: c.state) && c.state.profileID == .defaultProfile, "Previous Space did not go back to Default")
    }

    /// Relaunch and crash recovery read the saved records: each window comes back on its space, with its spaces. While the
    /// launch runs (the saved windows not installed yet) a window's spaces come from its launch list (`provisional`), so the
    /// strip, the title and Next Space never drop to the current space alone. The steps are `WindowManager.restore`'s; its
    /// daemon read is not run here.
    @Test func eachWindowComesBackOnItsOwnSpace() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let windows = fixture.services.windows
        windows.switchProfile(Self.work, in: fixture.a.state)
        windows.switchProfile(Self.play, in: fixture.b.state)
        let saved = try JSONDecoder().decode([WindowRecord].self, from: JSONEncoder().encode(windows.recordSaver.currentRecords()))

        // A new launch: the same daemon state, the windows from the records (WindowManager.restore's steps).
        let relaunch = try await Fixture(opening: false)
        defer { relaunch.close() }
        let restored = relaunch.services.windows
        restored.registry.isLaunching = true
        let launching = WindowState(record: try #require(saved.first { $0.id == fixture.a.state.id }), focusInput: relaunch.services.focusInput)
        restored.states[launching.id] = launching
        restored.registry.provisional[launching.id] = ["a1", "a2"]
        #expect(relaunch.bar(launching) == [Self.home, Self.work.rawValue], "during the launch window A lists \(relaunch.bar(launching))")
        restored.registry.clearProvisional()
        _ = restored.registry.apply { registry in
            registry = WindowRegistry(records: saved)
            return WindowRegistry.Changes()
        }
        for record in saved { restored.states[record.id] = WindowState(record: record, focusInput: relaunch.services.focusInput) }
        let a = try #require(restored.states[fixture.a.state.id]), b = try #require(restored.states[fixture.b.state.id])
        #expect(a.profileID == Self.work && b.profileID == Self.play, "the windows came back on \(a.profileID.rawValue), \(b.profileID.rawValue)")
        #expect(relaunch.bar(a) == [Self.home, Self.work.rawValue], "window A came back with \(relaunch.bar(a))")
        #expect(relaunch.bar(b) == [Self.home, Self.play.rawValue], "window B came back with \(relaunch.bar(b))")
        #expect(Set(restored.registry.members(of: a.id)) == ["a1", "a2"] && Set(restored.registry.members(of: b.id)) == ["b1", "b2"])
    }

    /// Two windows over 2,000 workspaces in 10 spaces, A with the ones in spaces 0-4: a window's spaces read the
    /// workspace list at most twice a pass however many workspaces it owns (field hang 68046daecf), also when the walk
    /// never finds every space.
    @Test func aWindowsSpacesReadTheWorkspaceListOncePerDaemon() throws {
        let services = try RoomLookupScaleTests.services(2_000)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store, rooms = RoomLookupScaleTests.rooms
        let low = store.workspaces.filter { Int($0.key!.rawValue.dropFirst())! % 10 < 5 }.map(\.id)
        let high = store.workspaces.map(\.id).filter { !Set(low).contains($0) }
        let a = try #require(services.windows.openWindow(workspaces: low, frame: CGRect(x: 120, y: 120, width: 900, height: 600)))
        let b = try #require(services.windows.openWindow(workspaces: high, frame: CGRect(x: 160, y: 120, width: 900, height: 600)))
        defer { for controller in [a, b] { controller.teardown(); controller.window?.close() } }
        let reads = store.workspaceListReads
        let spaces = withObservationTracking { services.windows.spaces(of: a.state) } onChange: {}
        #expect(store.workspaceListReads - reads <= 2, "a window's spaces read the list \(store.workspaceListReads - reads) times for 1,000 workspaces")
        #expect(Set(spaces).isSuperset(of: rooms.prefix(5)) && spaces.allSatisfy { rooms.prefix(5).contains($0) || $0 == a.state.profileID },
                "window A lists \(spaces.map(\.rawValue))")
        let other = services.windows.spaces(of: b.state)
        #expect(Set(other).isSuperset(of: rooms.suffix(5)) && other.allSatisfy { rooms.suffix(5).contains($0) || $0 == b.state.profileID },
                "window B lists \(other.map(\.rawValue))")
    }

    @MainActor
    final class Fixture {
        let services = AppServices(environment: AppEnvironment.current([:]))
        private(set) var controllers: [WindowController] = []
        let settings: SettingsController
        let url: URL
        /// The window sidebars draw from `DesignSettings.shared`, which these settings write: put back at close.
        private let savedShowSpaces = DesignSettings.shared.sidebarSections.showSpaces
        var a: WindowController { controllers[0] }
        var b: WindowController { controllers[1] }

        init(opening: Bool = true) async throws {
            _ = NSApplication.shared
            let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-spaces-per-window-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appending(path: "cmux.json")
            try Data("{}".utf8).write(to: url)
            AppActions.bind(services)
            settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: .shared,
                                          fileURL: url, managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            services.settings = settings
            await settings.reload()
            let store = services.machines.local.store
            let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(
                #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-mixed-order-v1"]}"#.utf8))
            store.noteHandshake(identity)
            store.connectionState = .connected(identity)
            store.apply(snapshot: Self.tree())
            services.windows.ordersWindowsIn = false
            guard opening else { return }
            for (index, keys) in [["a1", "a2"], ["b1", "b2"]].enumerated() {
                let frame = CGRect(x: 120 + 40 * index, y: 120, width: 900, height: 600)
                controllers.append(try #require(services.windows.openWindow(workspaces: keys, frame: frame)))
            }
        }

        /// The workspaces `state`'s window lists in the space it shows.
        func shown(_ state: WindowState) -> [String] {
            WindowProfiles.visible(services.windows.registry.members(of: state.id), profile: state.profileID, machines: services.machines)
        }

        /// The spaces `state`'s sidebar space bar lists.
        func bar(_ state: WindowState) -> [String] {
            SidebarSpaceBar.profiles(services.machines.local, window: state.id, windows: services.windows).map(\.id.rawValue)
        }

        /// Whether `controller`'s live sidebar hides its space strip once its rows have caught up with the window's spaces.
        func stripHidden(_ controller: WindowController) async throws -> Bool {
            let sidebar = controller.sidebar.container.sidebarView, expected = bar(controller.state).count
            try await PasswordManagerRouteTests.until({ controller.sidebar.model.profiles.count == expected },
                                                      report: { "the sidebar lists \(controller.sidebar.model.profiles.count) spaces, the window \(expected)" })
            sidebar.needsLayout = true
            sidebar.layoutSubtreeIfNeeded()
            return sidebar.profileBar.isHidden
        }

        func write(_ json: String) async throws {
            try Data(json.utf8).write(to: url)
            await settings.reload()
        }

        func close() {
            DesignSettings.shared.sidebarSections.showSpaces = savedShowSpaces
            for controller in controllers { controller.teardown(); controller.window?.close() }
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }

        /// Default holds a1, b1 and c1; Work holds a2; Play holds b2.
        static func tree() -> DaemonTree {
            let keys = ["a1", "a2", "b1", "b2", "c1"]
            var tree = DaemonTree(registryID: "s-local", workspaces: keys.enumerated().map { index, key in
                WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key), name: key, screens: [])
            })
            tree.personal = PersonalState(
                sessions: [SessionRecord(id: "s-local")],
                profiles: [ProfileSnapshot(id: .defaultProfile, name: "Default", index: 0), ProfileSnapshot(id: work, name: "Work", index: 1),
                           ProfileSnapshot(id: play, name: "Play", index: 2)],
                pins: [("a2", work), ("b2", play)].map { WorkspacePin(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: $0.0), profile: $0.1) },
                workspaces: keys.enumerated().map { PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: $1), index: $0) })
            return tree
        }
    }
}
