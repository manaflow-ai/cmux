import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextHistory
import CmuxNextHomeEngine
import CmuxNextSidebar
import Foundation
import Testing

/// Leo, 2026-12-07: "the chief does not appear in the forward/back history of workspaces". The titlebar's own
/// Back and Forward buttons, not only the trail model, walk A, B and the Chief: click A, then B, then the Chief's
/// row in the sidebar (as a click does, `SidebarNavigation.activate`); Back is enabled and shows B, Back again
/// shows A, Forward shows B and Forward again the Chief. Each press goes through the button's action
/// (`TitlebarToolbarBand.goBack` / `goForward`, what a click on the arrow sends), and each arrow is enabled
/// before it is pressed (a disabled arrow takes no click).
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ChiefTitlebarHistoryTests {
    private static func steps(_ services: AppServices) -> String {
        let trail = services.locationTrail.trail
        return trail.entries.enumerated().map { index, entry in
            (index == trail.cursor ? "*" : "") + (entry.location.workspaceTitle ?? entry.location.workspace)
        }.joined(separator: " > ")
    }

    /// Clicks `workspace`'s row and waits until its focus is the trail's current step.
    private static func click(_ workspace: WorkspaceModel, in window: WindowController, _ services: AppServices) async throws {
        SidebarNavigation.activate(.workspace(WorkspaceID(workspace.id)), in: window, services)
        try await PasswordManagerRouteTests.until({ window.content?.workspace === workspace && window.focus.state.pane != nil },
                                                  report: { "the window never showed \(workspace.id): shows \(String(describing: window.state.workspaceID))" })
        // The click's focus on its terminal (the test window is never key, so nothing else hands it the keys).
        let pane = try #require(workspace.screens.first?.panes.first.flatMap { window.content?.paneController(key: $0.id) }, "no pane")
        window.focus.send(.focusPane(pane.paneKey, source: .programmatic))
        try await PasswordManagerRouteTests.until({ services.locationTrail.trail.current?.location.workspace == workspace.id },
                                                  report: { "\(workspace.id) is not the trail's current step: \(Self.steps(services))" })
        // A person stays a moment: a step left sooner than the coalesce interval is a sweep the next one replaces.
        try await Task.sleep(for: .seconds(LocationTrail.defaultCoalesceInterval + 0.25))
    }

    /// Presses the titlebar arrow as a click does, after checking it is enabled, and waits for `expected`.
    private static func press(_ direction: LocationTrailDirection, in window: WindowController, expect expected: String,
                              _ services: AppServices, _ label: String) async throws {
        let band = window.root.toolbarBand
        #expect(band.historyButton(direction).isEnabled, "\(label): the \(direction) arrow is disabled: \(Self.steps(services))")
        direction == .back ? band.goBack() : band.goForward()
        try await PasswordManagerRouteTests.until({ window.state.workspaceID == expected }, report: {
            "\(label) shows \(String(describing: window.state.workspaceID)), not \(expected): \(Self.steps(services))"
        })
        // Let the arrival settle: it must not record a step or move the cursor.
        try await Task.sleep(for: .milliseconds(400))
    }

    @Test func titlebarArrowsWalkWorkspacesAndTheChiefClickedInTheSidebar() async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let keyWindow = services.keyWindowSource
            defer { services.keyWindowSource = keyWindow }
            let (window, home) = try await HomeSplitKeysTests.showHome(services, connection)
            services.keyWindowSource = { [weak window] in window?.window }
            window.focus.send(.windowKey(true))
            try await PasswordManagerRouteTests.until({ window.focus.state.windowKey }, report: { "the window's focus never took the key" })

            let a = try await MoveToNewWindowTests.newWorkspace(services)
            let b = try await MoveToNewWindowTests.newWorkspace(services)
            try await Self.click(a, in: window, services)
            try await Self.click(b, in: window, services)

            // Click the Chief's row in the sidebar.
            let chief = try #require(SidebarNavigation.selectedItem(page: nil, workspace: home.id, layout: window.sidebar.model.layout,
                                                                    room: window.state.profileID.rawValue, home: home.id),
                                     "the sidebar has no Chief row")
            SidebarNavigation.activate(chief, in: window, services)
            try await PasswordManagerRouteTests.until({
                window.state.workspaceID == home.id && services.locationTrail.trail.current?.location.workspace == home.id
            }, report: { "the Chief's row click is not a trail step: \(Self.steps(services))" })
            try await Task.sleep(for: .milliseconds(400))
            let count = services.locationTrail.trail.entries.count
            #expect(services.locationTrail.trail.entries.suffix(3).map(\.location.workspace) == [a.id, b.id, home.id], "\(Self.steps(services))")
            #expect(!window.root.toolbarBand.historyButton(.forward).isEnabled, "Forward is enabled at the newest step")

            try await Self.press(.back, in: window, expect: b.id, services, "Back from the Chief")
            try await Self.press(.back, in: window, expect: a.id, services, "Back again")
            try await Self.press(.forward, in: window, expect: b.id, services, "Forward")
            try await Self.press(.forward, in: window, expect: home.id, services, "Forward to the Chief")
            #expect(services.locationTrail.trail.current?.location.workspace == home.id, "\(Self.steps(services))")
            #expect(services.locationTrail.trail.entries.count == count, "the arrows added steps: \(Self.steps(services))")
            #expect(!window.root.toolbarBand.historyButton(.forward).isEnabled, "Forward is still enabled back on the Chief")
            #expect(window.root.toolbarBand.historyButton(.back).isEnabled, "Back is disabled back on the Chief")
        }
    }
}
