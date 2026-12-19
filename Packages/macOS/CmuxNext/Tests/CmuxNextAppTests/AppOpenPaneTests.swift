import AppKit
@testable import CmuxNextApp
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

    @Test func aHiddenRepeatRefusesWithoutMovingSelectionOrDuplicatingTheTab() async throws {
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
        defer { window.teardown(); window.window?.close() }
        try await PasswordManagerRouteTests.until { window.content?.panes.count == 1 }
        let pane = try #require(window.content?.panes.values.first)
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
}
