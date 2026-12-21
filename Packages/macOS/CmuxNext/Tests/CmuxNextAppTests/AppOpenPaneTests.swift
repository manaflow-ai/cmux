import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextApps
@testable import CmuxNextDaemon
import CmuxNextPages
import Testing

/// Exercise the real tab store with a local page and an offscreen window. No running app host required.
@MainActor @Suite(.serialized)
struct AppOpenPaneTests {
    private final class Page: InternalPageProvider {
        let page = AppPanePage.pageID("local/fixture")
        let title = "Fixture"
        let symbol = "square"
        func makeView(for key: String, in window: WindowController?) -> NSView { NSView() }
    }

    /// A window showing one workspace with one terminal pane.
    private func windowWithPane() async throws -> (AppServices, WindowController, PaneController) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let model = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(model.id), panes: [model])
        let key = WorkspaceKey(rawValue: "app-open")
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: key, name: "Fixture", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: key, index: 0)])
        store.apply(snapshot: tree)
        let window = try #require(services.windows.openWindow(workspaces: [key.rawValue]))
        try await PasswordManagerRouteTests.until { window.content?.panes.count == 1 }
        return (services, window, try #require(window.content?.panes.values.first))
    }

    @Test func aHiddenRepeatRefusesWithoutMovingSelectionOrDuplicatingTheTab() async throws {
        let (services, window, pane) = try await windowWithPane()
        defer { window.teardown(); window.window?.close() }
        let provider = Page()
        services.pages.register(provider)
        let page = provider.page
        let original = try #require(pane.stripModel.selectedID)
        try services.apps.openPane(page, in: window, focus: false, runningCommand: false)
        let tab = try #require(services.pages.keys(of: page).first)
        #expect(pane.stripModel.selectedID == original)

        do {
            try services.apps.openPane(page, in: window, focus: false, runningCommand: false)
            Issue.record("The second open left the pane hidden and reported success")
        } catch {
            guard case .needsFocus = error else { throw error }
            #expect(AppStoreHandlers.failure(error).message.contains("--focus"))
        }
        try services.apps.openPane(page, in: window, focus: false, runningCommand: true)
        #expect(pane.stripModel.selectedID == original)
        try services.apps.openPane(page, in: window, focus: true, runningCommand: false)
        #expect(pane.stripModel.selectedID?.rawValue == tab)
        try services.apps.openPane(page, in: window, focus: false, runningCommand: false)
        #expect(services.pages.keys(of: page) == [tab])
    }

    @Test func missingWindowAndEmptyWindowBothRefuse() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let window = WindowController(state: WindowState(record: record), services: services, frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        defer { window.teardown(); window.window?.close() }
        for target in [nil, window] {
            do {
                try services.apps.openPane(Page().page, in: target, focus: false, runningCommand: false)
                Issue.record("Opening without a pane succeeded")
            } catch {
                switch (target, error) {
                case (nil, .noWindow), (.some, .noPane): break
                default: throw error
                }
            }
        }
    }

    /// Every app tab (restored, moved, titled, top page) gets its page through `pageProvider`: an app
    /// the person turned off or removed has none, so its tab never mounts the page again.
    @Test func aTurnedOffOrRemovedAppHasNoPageProvider() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        func record(_ id: String, installed: Bool, enabled: Bool) throws -> AppRecord {
            try #require(AppRecord(json: [
                "id": .string(id), "installed": .bool(installed), "enabled": .bool(enabled),
                "manifest": ["id": .string(id), "manifestVersion": 2, "version": "1.0.0", "name": "Fixture",
                             "implements": ["cmux.pane/1": ["export": "renderPane"]]],
            ]))
        }
        services.apps.client.applyListed([
            try record("local/on", installed: true, enabled: true),
            try record("local/off", installed: true, enabled: false),
            try record("local/removed", installed: false, enabled: true),
        ])
        #expect(services.apps.pageProvider(appID: "local/on") != nil)
        #expect(services.apps.pageProvider(appID: "local/off") == nil)
        #expect(services.apps.pageProvider(appID: "local/removed") == nil)
    }

    /// A web app opens through `openBrowser`, which places the tab in the focused pane. With a top page
    /// covering the workspace (no pane is focused), that open refuses with a reason the caller
    /// reports, as it did before this change, rather than reporting success with nothing shown.
    @Test func aWebAppOpenWithNoFocusedPaneRefusesInsteadOfSucceedingSilently() async throws {
        let (services, window, pane) = try await windowWithPane()
        defer { window.teardown(); window.window?.close() }
        let tabs = pane.pane.tabs.count
        window.parkContentForPage()
        #expect(services.windows.active?.focusedPane == nil)
        var ran = false
        let refusal = services.registry.capturingRefusal {
            ran = services.registry.perform("openBrowser", invocation: ActionInvocation(
                arguments: ["url": .string("https://example.com/")], origin: .cli, focusRequested: false))
        }
        #expect(!ran || refusal != nil, "a web app open with no pane must not report success")
        #expect(pane.pane.tabs.count == tabs)
    }
}
