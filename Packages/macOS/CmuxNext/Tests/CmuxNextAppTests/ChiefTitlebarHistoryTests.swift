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

    /// Clicks `workspace`'s row and lets the trail learn of it only as the app's settles do: first the pane before
    /// it names its tab, then the same focus once it does (no programmatic focus), and waits until it is the trail's
    /// current step.
    private static func clickAsTheAppSettles(_ workspace: WorkspaceModel, in window: WindowController,
                                             _ services: AppServices) async throws {
        SidebarNavigation.activate(.workspace(WorkspaceID(workspace.id)), in: window, services)
        try await PasswordManagerRouteTests.until({ window.content?.workspace === workspace && window.focus.state.pane != nil },
                                                  report: { "the window never showed \(workspace.id): shows \(String(describing: window.state.workspaceID))" })
        let observer = try #require(window.focus.settledObserver, "the window has no settle observer")
        var settle = window.focus.state
        let paneKey = try #require(settle.pane, "no focused pane")
        let index = try #require(settle.topology.panes.firstIndex { $0.id == paneKey }, "the topology has no focused pane")
        let tab = try #require(settle.topology.panes[index].selected ?? settle.topology.panes[index].tabs.first?.id, "the pane has no tab")
        settle.topology.panes[index].selected = nil
        observer(settle)
        settle.topology.panes[index].selected = tab
        observer(settle)
        try await PasswordManagerRouteTests.until({ services.locationTrail.trail.current?.location.workspace == workspace.id },
                                                  report: { "\(workspace.id) is not the trail's current step: \(Self.steps(services))" })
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

    /// Clicks the titlebar arrow as the mouse does: the window's hit test at the arrow's center must find the
    /// arrow (nothing over it takes the click), then its own `mouseDown` runs with the release already queued,
    /// the path a real click takes through `TitlebarBandButton` (its long-press menu loop reads the release).
    private static func mouseClick(_ direction: LocationTrailDirection, in window: WindowController, expect expected: String,
                                   _ services: AppServices, _ label: String) async throws {
        let button = window.root.toolbarBand.historyButton(direction)
        let nsWindow = try #require(window.window, "no window")
        #expect(button.isEnabled, "\(label): the \(direction) arrow is disabled: \(Self.steps(services))")
        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let frameView = try #require(nsWindow.contentView?.superview, "no frame view")
        let hit = frameView.hitTest(frameView.convert(center, from: nil))
        #expect(hit === button, "\(label): a click at the \(direction) arrow's center lands on \(String(describing: hit))")
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: nsWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                            pressure: type == .leftMouseUp ? 0 : 1))
        }
        let down = try event(.leftMouseDown)
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        (hit ?? button).mouseDown(with: down)
        try await PasswordManagerRouteTests.until({ window.state.workspaceID == expected }, report: {
            "\(label) by mouse shows \(String(describing: window.state.workspaceID)), not \(expected): \(Self.steps(services))"
        })
        try await Task.sleep(for: .milliseconds(400))
    }

    /// Leo, 2026-12-15: Back "didn't work" from the Chief in a recording. The same walk as below, each arrow
    /// clicked through the mouse path instead of its action.
    @Test func titlebarArrowsTakeAMouseClickAfterTheChiefClickedInTheSidebar() async throws {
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
            let chief = try #require(SidebarNavigation.selectedItem(page: nil, workspace: home.id, layout: window.sidebar.model.layout,
                                                                    room: window.state.profileID.rawValue, home: home.id),
                                     "the sidebar has no Chief row")
            SidebarNavigation.activate(chief, in: window, services)
            try await PasswordManagerRouteTests.until({
                window.state.workspaceID == home.id && services.locationTrail.trail.current?.location.workspace == home.id
            }, report: { "the Chief's row click is not a trail step: \(Self.steps(services))" })
            try await Task.sleep(for: .milliseconds(400))

            try await Self.mouseClick(.back, in: window, expect: b.id, services, "Back from the Chief")
            try await Self.mouseClick(.back, in: window, expect: a.id, services, "Back again")
            try await Self.mouseClick(.forward, in: window, expect: b.id, services, "Forward")
            try await Self.mouseClick(.forward, in: window, expect: home.id, services, "Forward to the Chief")
        }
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

    /// Leo: "Back didn't work". The live trail after alpha, beta and the Chief listed beta only, so a walk of two
    /// Back steps was unproven: here each click reaches the trail only through the app's settle pair (the pane before
    /// it names its tab, then once it does), and Back twice from the Chief lands on alpha.
    @Test func backTwiceFromTheChiefLandsOnTheFirstOfTwoSidebarClicks() async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let keyWindow = services.keyWindowSource
            defer { services.keyWindowSource = keyWindow }
            let (window, home) = try await HomeSplitKeysTests.showHome(services, connection)
            services.keyWindowSource = { [weak window] in window?.window }
            window.focus.send(.windowKey(true))
            try await PasswordManagerRouteTests.until({ window.focus.state.windowKey }, report: { "the window's focus never took the key" })

            let alpha = try await MoveToNewWindowTests.newWorkspace(services)
            let beta = try await MoveToNewWindowTests.newWorkspace(services)
            try await Self.clickAsTheAppSettles(alpha, in: window, services)
            try await Self.clickAsTheAppSettles(beta, in: window, services)

            let chief = try #require(SidebarNavigation.selectedItem(page: nil, workspace: home.id, layout: window.sidebar.model.layout,
                                                                    room: window.state.profileID.rawValue, home: home.id),
                                     "the sidebar has no Chief row")
            SidebarNavigation.activate(chief, in: window, services)
            try await PasswordManagerRouteTests.until({
                window.state.workspaceID == home.id && services.locationTrail.trail.current?.location.workspace == home.id
            }, report: { "the Chief's row click is not a trail step: \(Self.steps(services))" })
            try await Task.sleep(for: .milliseconds(400))
            #expect(services.locationTrail.trail.entries.suffix(3).map(\.location.workspace) == [alpha.id, beta.id, home.id],
                    "\(Self.steps(services))")

            try await Self.press(.back, in: window, expect: beta.id, services, "Back from the Chief")
            try await Self.press(.back, in: window, expect: alpha.id, services, "Back again")
            #expect(services.locationTrail.trail.current?.location.workspace == alpha.id, "\(Self.steps(services))")
        }
    }

    /// Leo: "Back didn't work" after clicking workspaces and the Chief in the sidebar. In the app the trail
    /// logged every one of those clicks as `settle skipped: no location (target content, pane …)` and the daemon listed no
    /// location step: a click's first settle can come before the window can name the focused pane's tab, and the settle
    /// once it can carries the same focus (workspace, target, pane), which the trail's settle filter then dropped as
    /// already seen. A step was never recorded. Here the observer gets that pair: a settle whose pane has no selected tab
    /// yet, then the same settle once the tab is known; the second must reach the trail.
    @Test func aSettleBeforeThePaneNamesItsTabDoesNotHideTheSettleOnceItDoes() async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let keyWindow = services.keyWindowSource
            defer { services.keyWindowSource = keyWindow }
            let (window, _) = try await HomeSplitKeysTests.showHome(services, connection)
            services.keyWindowSource = { [weak window] in window?.window }
            window.focus.send(.windowKey(true))
            try await PasswordManagerRouteTests.until({ window.focus.state.windowKey }, report: { "the window's focus never took the key" })

            let a = try await MoveToNewWindowTests.newWorkspace(services)
            let b = try await MoveToNewWindowTests.newWorkspace(services)
            try await Self.click(a, in: window, services)
            try await Self.click(b, in: window, services)
            let paneModel = try #require(b.screens.first?.panes.first, "b has no pane")
            let paneKey = try #require(window.focus.state.pane, "no focused pane")
            // A second tab, so a settle can name a tab other than the trail's current one.
            let page = try await MoveToNewWindowTests.browserTab(in: paneModel, services, connection)
            try await PasswordManagerRouteTests.until({ window.focus.state.topology.pane(paneKey)?.tab(page.id) != nil },
                                                      report: { "the focus topology never listed \(page.id)" })
            try await Task.sleep(for: .milliseconds(600))
            let current = try #require(services.locationTrail.trail.current?.location.key.tab, "the trail has no current step")
            let other = try #require(window.focus.state.topology.pane(paneKey)?.tabs.map(\.id).first { $0 != current }, "no other tab")
            let observer = try #require(window.focus.settledObserver, "the window has no settle observer")

            var settle = window.focus.state
            settle.target = .findBar // a settle the observer has not seen yet
            let index = try #require(settle.topology.panes.firstIndex { $0.id == paneKey })
            settle.topology.panes[index].selected = nil
            observer(settle)
            #expect(services.locationTrail.trail.current?.location.key.tab == current, "a settle with no tab moved the trail")

            settle.topology.panes[index].selected = other
            observer(settle)
            try await PasswordManagerRouteTests.until({ services.locationTrail.trail.current?.location.key.tab == other }, within: .seconds(3),
                                                      report: { "the settle naming \(other) never reached the trail: \(Self.steps(services))" })
        }
    }
}
