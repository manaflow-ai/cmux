import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// When the person has more than one committed space in a window's instance and `sidebar.showSpaces` is
/// unset, cmux automatically enables `sidebar.showSpaces`. An explicit `false` (Hide Spaces or Settings)
/// stays off, and incognito spaces, separate `New Window` instances (`SpaceInstances`), and uncommitted
/// Create a Space drafts do not trigger it.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SpacesAutoShowTests {
    private static let work = ProfileID(rawValue: "room-work")

    private struct Harness {
        let services: AppServices
        let settings: SettingsController
        let design: DesignSettings
        let url: URL
        var store: DaemonStore { services.machines.local.store }

        func savedShowSpaces() -> Bool? {
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return (root["sidebar"] as? [String: Any])?["showSpaces"] as? Bool
        }

        func apply(profiles: [ProfileID]) {
            var tree = DaemonTree(registryID: "s-local", workspaces: [
                WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "k1"), name: "k1", screens: []),
            ])
            tree.personal = PersonalState(
                sessions: [SessionRecord(id: "s-local")],
                profiles: profiles.enumerated().map { index, id in
                    ProfileSnapshot(id: id, name: "Space \(index + 1)", index: index)
                },
                pins: [],
                workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "k1"), index: 0)])
            store.apply(snapshot: tree)
        }

        func until(_ condition: () -> Bool, within timeout: Duration = .seconds(10)) async {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        func tearDown() {
            services.spacesAutoShow.stop()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    private func make(settings json: String = "{}", profiles: [ProfileID]) async throws -> Harness {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-spaces-autoshow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(json.utf8).write(to: url)
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let design = DesignSettings()
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: design,
                                          fileURL: url, managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        services.settings = settings
        await settings.reload()

        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(
            #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-mixed-order-v1"]}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let harness = Harness(services: services, settings: settings, design: design, url: url)
        harness.apply(profiles: profiles)
        return harness
    }

    /// One space leaves `sidebar.showSpaces` off; adding a second space enables it in cmux.json and live design settings.
    @Test func addingASecondSpaceEnablesShowSpaces() async throws {
        let h = try await make(profiles: [.defaultProfile])
        defer { h.tearDown() }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!h.services.windows.spacesShown)
        #expect(!h.design.sidebarSections.showSpaces)
        #expect(h.savedShowSpaces() == nil)

        h.apply(profiles: [.defaultProfile, Self.work])
        await h.until { h.services.windows.spacesShown && h.savedShowSpaces() == true }
        #expect(h.services.windows.spacesShown)
        #expect(h.design.sidebarSections.showSpaces)
        #expect(h.savedShowSpaces() == true)
    }

    /// Already having >1 space on load with an unset key enables `sidebar.showSpaces`, and Hide Spaces persists `false`
    /// so it stays hidden.
    @Test func existingMultipleSpacesAutoEnableAndExplicitHideStaysOff() async throws {
        let h = try await make(profiles: [.defaultProfile, Self.work])
        defer { h.tearDown() }
        await h.until { h.services.windows.spacesShown && h.savedShowSpaces() == true }
        #expect(h.services.windows.spacesShown)

        #expect(h.services.registry.perform("sidebar.spaces.hide"))
        await h.until { !h.services.windows.spacesShown && h.savedShowSpaces() == false }
        #expect(!h.services.windows.spacesShown)
        #expect(h.savedShowSpaces() == false)

        // Adding another space after explicitly hiding Spaces does not override the explicit `false`.
        h.apply(profiles: [.defaultProfile, Self.work, ProfileID(rawValue: "room-third")])
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!h.services.windows.spacesShown)
        #expect(h.savedShowSpaces() == false)
    }

    /// Separate `New Window` instances (one space each) and incognito spaces do not enable `sidebar.showSpaces`.
    @Test func separateWindowInstancesAndIncognitoSpacesDoNotEnableShowSpaces() async throws {
        let h = try await make(profiles: [.defaultProfile])
        defer { h.tearDown() }
        let otherWindowSpace = ProfileID(rawValue: "room-window-2")
        let incognitoSpace = ProfileID(rawValue: "room-incognito")
        h.services.windows.spaceInstances.assign(otherWindowSpace, to: "instance-2")
        h.services.windows.incognitoSpaceMarks.mark(incognitoSpace)
        h.apply(profiles: [.defaultProfile, otherWindowSpace, incognitoSpace])
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!h.services.windows.spacesShown)
        #expect(h.savedShowSpaces() == nil)
    }

    /// A Create a Space draft stays out of the count while open or cancelling; confirming it enables `sidebar.showSpaces`.
    @Test func composerDraftDoesNotEnableUntilConfirmed() async throws {
        let h = try await make(profiles: [.defaultProfile])
        defer { h.tearDown() }
        let cancelled = ProfileID(rawValue: "room-cancelled")
        h.services.spacesAutoShow.holdDraft(cancelled.rawValue)
        h.apply(profiles: [.defaultProfile, cancelled])
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!h.services.windows.spacesShown, "an open composer draft enabled Show Spaces early")

        h.services.spacesAutoShow.cancelDraft(cancelled.rawValue)
        h.apply(profiles: [.defaultProfile])
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!h.services.windows.spacesShown, "a cancelled composer draft enabled Show Spaces")
        #expect(h.savedShowSpaces() == nil)

        let confirmed = ProfileID(rawValue: "room-confirmed")
        h.services.spacesAutoShow.holdDraft(confirmed.rawValue)
        h.apply(profiles: [.defaultProfile, confirmed])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!h.services.windows.spacesShown)

        h.services.spacesAutoShow.releaseDraft(confirmed.rawValue)
        await h.until { h.services.windows.spacesShown && h.savedShowSpaces() == true }
        #expect(h.services.windows.spacesShown)
        #expect(h.savedShowSpaces() == true)
    }

    /// A managed policy setting `sidebar.showSpaces` to false is respected even when >1 space exists.
    @Test func managedShowSpacesFalseIsNotOverridden() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-spaces-managed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data("{}".utf8).write(to: url)
        let services = AppServices(environment: AppEnvironment.current([:]))
        defer {
            services.spacesAutoShow.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        AppActions.bind(services)
        let design = DesignSettings()
        let managed = ManagedPreferences(forced: ["sidebar.showSpaces": .bool(false)], recommended: [:], policy: [:], diagnostics: [])
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: design,
                                          fileURL: url, managedReader: FixedManagedPreferenceReader(managed), managedWatchFiles: [])
        services.settings = settings
        await settings.reload()

        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(
            #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-mixed-order-v1"]}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let h = Harness(services: services, settings: settings, design: design, url: url)
        h.apply(profiles: [.defaultProfile, Self.work])
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!services.windows.spacesShown)
        #expect(h.savedShowSpaces() == nil)
    }
}
