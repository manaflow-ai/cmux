import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextHistory
import CmuxNextHomeEngine
import Foundation
import Testing

/// Leo, 2026-12-07: "the chief does not appear in the forward/back history of workspaces. when you
/// click into it, there is no additional history line that you can go back and forth to." The
/// docked Home (the Chief) is a step of Back and Forward like any workspace: workspace A, then
/// Chief, then Back shows A and Forward shows the Chief again. Showing the Chief again while it is
/// shown adds no second step.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ChiefTrailTests {
    private static func steps(_ services: AppServices) -> String {
        services.locationTrail.trail.entries.map { "\($0.location.workspaceTitle ?? $0.location.workspace)/\($0.location.title)" }
            .joined(separator: " > ")
    }

    @Test func chiefIsABackAndForwardStepLikeAnyWorkspace() async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let keyWindow = services.keyWindowSource
            defer { services.keyWindowSource = keyWindow }
            let (window, home) = try await HomeSplitKeysTests.showHome(services, connection)
            services.keyWindowSource = { [weak window] in window?.window }
            // The test window is never key: its focus machine is told so (as AttentionRingTimingTests does), or no settle
            // names a pane's content and no workspace is a step.
            window.focus.send(.windowKey(true))
            try await PasswordManagerRouteTests.until({ window.focus.state.windowKey }, report: { "the window's focus never took the key" })
            let trail = services.locationTrail

            // Click workspace A in the sidebar.
            let a = try await MoveToNewWindowTests.newWorkspace(services)
            services.windows.show(workspaceID: a.id, in: window.state, from: .thisWindow)
            try await PasswordManagerRouteTests.until({ window.content?.workspace === a && window.focus.state.pane != nil },
                                                      report: { "the window never showed A: shows \(String(describing: window.state.workspaceID)), A \(a.id)" })
            // The click's focus on A's terminal (the test window is never key, so nothing else hands it the keys).
            let aPane = try #require(a.screens.first?.panes.first.flatMap { window.content?.paneController(key: $0.id) }, "A has no pane")
            window.focus.send(.focusPane(aPane.paneKey, source: .programmatic))
            try await PasswordManagerRouteTests.until({ trail.trail.current?.location.workspace == a.id }, report: {
                "A is not the trail's current step: \(Self.steps(services)); shows \(String(describing: window.state.workspaceID)), A \(a.id), "
                    + "Home \(home.id), focus \(window.focus.state.topology.workspace ?? "-")/\(window.focus.state.pane ?? "-") \(window.focus.state.target)"
            })
            // A person stays on A before clicking the Chief: a step left sooner than the trail's coalesce interval is a
            // quick sweep, replaced by the next one, and Back would have no A to return to.
            try await Task.sleep(for: .seconds(LocationTrail.defaultCoalesceInterval + 0.25))

            // Click the Chief: Home's own step after A.
            #expect(services.registry.perform("home.show", invocation: ActionInvocation(origin: .user)))
            try await PasswordManagerRouteTests.until({
                window.state.workspaceID == home.id && trail.trail.current?.location.workspace == home.id
            }, report: { "the Chief is not a trail step: \(Self.steps(services))" })
            let count = trail.trail.entries.count

            // Clicking it again while it is shown adds no step.
            #expect(services.registry.perform("home.show", invocation: ActionInvocation(origin: .user)))
            try await Task.sleep(for: .milliseconds(500))
            #expect(trail.trail.entries.count == count, "a repeated Chief click added a step: \(Self.steps(services))")
            // The Chief is the step right after A. Home shown before A is an earlier visit of its own and stays in the trail.
            #expect(trail.trail.entries.suffix(2).map(\.location.workspace) == [a.id, home.id], "\(Self.steps(services))")

            // Back: A. Forward: the Chief.
            #expect(trail.canNavigate(.back, in: window))
            #expect(trail.navigate(.back))
            try await PasswordManagerRouteTests.until({ window.state.workspaceID == a.id },
                                                      report: { "Back shows \(String(describing: window.state.workspaceID)): \(Self.steps(services))" })
            #expect(trail.canNavigate(.forward, in: window))
            #expect(trail.navigate(.forward))
            try await PasswordManagerRouteTests.until({ window.state.workspaceID == home.id },
                                                      report: { "Forward shows \(String(describing: window.state.workspaceID)): \(Self.steps(services))" })
            try await Task.sleep(for: .milliseconds(300))
            #expect(trail.trail.current?.location.workspace == home.id, "Forward's settle moved the cursor: \(Self.steps(services))")
            #expect(trail.trail.entries.count == count, "Back and Forward added steps: \(Self.steps(services))")
        }
    }
}
