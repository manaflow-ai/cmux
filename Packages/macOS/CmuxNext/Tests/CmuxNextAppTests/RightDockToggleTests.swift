import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// End-to-end tests for the right dock default shortcut (⌥⌘B), View menu placement, keybinding table routing,
/// reliable open/close state transitions (including focused dock, CLI toggle, rapid double-toggle, and hidden-by-
/// default Classic Dock restoration), and `keepsWorkspaceViewVisible` guard (cmux#74660).
@MainActor @Suite(.serialized, .closesItsWindows)
struct RightDockToggleTests {
    typealias Fixture = SidebarMultiViewWindowTests.Fixture

    private func rim(of view: NSView) -> NSView? {
        view.subviews.first { $0.identifier?.rawValue == "cmux.dock.rim" }
    }

    // MARK: - Default shortcut, keybinding wiring & View menu item

    @Test func toggleRightDockDefaultsToCmdOptBWithNoConflictsAndRoutesInKeyTable() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let registry = services.registry

        let expected = Shortcut("b", modifiers: [.command, .option])
        #expect(registry.effectiveShortcut(for: "window.toggleDockRight") == expected)
        #expect(registry.shortcutConflicts().isEmpty, "conflicts: \(registry.shortcutConflicts())")

        // The live KeyBindingTable binds ⌥⌘B to window.toggleDockRight at .default source.
        let table = RegistryKeyBindings(registry).table
        let resolved = table.resolve([expected], in: KeyContext(), isRunnable: { _ in true }).winner
        #expect(resolved?.command == "window.toggleDockRight")
        #expect(resolved?.source == .default)

        // User overrides and unbinding still take precedence over the default shortcut.
        let custom = Shortcut("d", modifiers: [.command, .option, .shift])
        registry.setShortcutOverride(custom, for: "window.toggleDockRight")
        #expect(registry.effectiveShortcut(for: "window.toggleDockRight") == custom)
        registry.setShortcutOverride(nil, for: "window.toggleDockRight")
        #expect(registry.effectiveShortcut(for: "window.toggleDockRight") == nil)
        registry.removeShortcutOverride(for: "window.toggleDockRight")
        #expect(registry.effectiveShortcut(for: "window.toggleDockRight") == expected)
    }

    @Test func viewMenuPlacesToggleRightDockBeneathToggleLeftSidebarWithCmdOptB() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let bar = MainMenu.make(registry: services.registry)
        let view = try #require(MainMenuPlacementTests.topMenu(.view, in: bar))
        let ids = view.items.map { $0.representedObject as? String }
        let leftIndex = try #require(ids.firstIndex(of: "toggleSidebar"))
        let rightIndex = try #require(ids.firstIndex(of: "window.toggleDockRight"))
        #expect(rightIndex == leftIndex + 1, "expected Toggle Right Dock directly beneath Toggle Left Sidebar: \(ids)")

        let item = view.items[rightIndex]
        #expect(item.keyEquivalent == "b")
        #expect(item.keyEquivalentModifierMask.intersection([.control, .option, .shift, .command]) == [.option, .command])
    }

    // MARK: - Toggle state transitions

    /// A Classic Dock restored hidden by default on the right edge stays off screen until Cmd-Opt-B opens it,
    /// then opens and closes reliably on repeated toggles (cmux#74660).
    @Test func hiddenRightDockOpensAndClosesReliablyOnToggle() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }
            AppActions.bind(f.services)
            let registry = f.services.registry

            // Classic migration docks the restored Dock on the right, hidden by default.
            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.controller.frameDockWhenReported("k0", at: .right, hidden: true)
            f.frame()

            #expect(f.state.docks.dock(at: .right)?.workspace == "k0")
            #expect(f.state.docks.dock(at: .right)?.hidden == true)
            #expect(f.shown == ["k1"], "hidden right dock should not appear on screen by default: \(f.shown)")
            #expect(registry.action(for: "window.toggleDockRight")?.paletteState?() == false)

            // First Cmd-Opt-B opens the right dock on the right edge beside the stage.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.state.docks.dock(at: .right)?.hidden == false)
            #expect(f.shown == ["k0", "k1"])
            #expect(registry.action(for: "window.toggleDockRight")?.paletteState?() == true)
            let stage = try #require(f.windowFrame("k1")), dock = try #require(f.windowFrame("k0"))
            #expect(stage.maxX <= dock.minX, "right dock should sit right of stage: \(stage) vs \(dock)")

            let host = f.controller.root.contentHost
            let seam = CGPoint(x: (stage.maxX + dock.minX) / 2, y: dock.midY)
            let handle = try #require(host.hitTest(host.superview?.convert(seam, from: nil) ?? seam))
            #expect(handle.identifier?.rawValue == "cmux.window.rightDock.divider")
            func mouse(_ type: NSEvent.EventType, _ dx: CGFloat) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: seam.x + dx, y: seam.y), modifierFlags: [],
                                                timestamp: 0, windowNumber: host.window?.windowNumber ?? 0, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1))
            }
            handle.mouseDown(with: try mouse(.leftMouseDown, 0))
            handle.mouseDragged(with: try mouse(.leftMouseDragged, -40))
            let grown = try #require(f.windowFrame("k0"))
            #expect(abs(grown.minX - dock.minX + 40) <= 2)
            handle.mouseDragged(with: try mouse(.leftMouseDragged, 20))
            handle.mouseUp(with: try mouse(.leftMouseUp, 20))
            let resized = try #require(f.windowFrame("k0"))
            #expect(abs(resized.minX - dock.minX - 20) <= 2)
            #expect(resized.maxX == dock.maxX)

            // Second Cmd-Opt-B closes it cleanly.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.state.docks.dock(at: .right)?.hidden == true)
            #expect(f.shown == ["k1"])
            #expect(registry.action(for: "window.toggleDockRight")?.paletteState?() == false)

            #expect(!host.subviews.contains { $0.identifier == handle.identifier })

            // Third Cmd-Opt-B opens it again.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.windowFrame("k0") == resized)
            #expect(f.state.docks.dock(at: .right)?.hidden == false)
            #expect(f.shown == ["k0", "k1"])
        }
    }

    /// Closing the right dock while focus is inside the right dock succeeds for both keyboard/user and CLI runs
    /// (and even when `stageWorkspaceID` was nil), never re-opening itself in `arrangeOnScreen()`.
    @Test func closingFocusedRightDockSwitchesToStageAndNeverReopensItself() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }
            AppActions.bind(f.services)
            let registry = f.services.registry

            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.controller.dockWorkspace("k0", at: .right)
            f.frame()
            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            try #require(f.state.workspaceID == "k0")

            // 1. Keyboard/user close while focused on the right dock.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.state.docks.dock(at: .right)?.hidden == true)
            #expect(f.state.workspaceID == "k1")
            #expect(f.shown == ["k1"])

            // 2. CLI close (`allowsViewChange: false`) while focused on the right dock.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            try #require(f.state.workspaceID == "k0")
            ActionRunScope.$current.withValueInTask(ActionRunScope(origin: .cli, allowsViewChange: false)) {
                #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .cli)))
            }
            f.frame()
            #expect(f.state.docks.dock(at: .right)?.hidden == true, "CLI toggle did not hide focused right dock")
            #expect(f.state.workspaceID == "k1")
            #expect(f.shown == ["k1"])

            // 3. Even if `stageWorkspaceID` was cleared to nil while focused on the right dock, closing falls back
            // to a listed non-docked workspace instead of trapping the dock open.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.state.stageWorkspaceID = nil
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.state.docks.dock(at: .right)?.hidden == true, "nil stageWorkspaceID trapped right dock open")
            #expect(f.state.workspaceID != "k0")
            #expect(!f.shown.contains("k0"))
        }
    }

    /// Rapid double-toggles on an empty edge never start a second create; the second press flips the pending dock
    /// to hidden so it arrives docked and closed.
    @Test func rapidDoubleToggleWhileCreatingDedupesAndTogglesPendingVisibility() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }
            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.frame()

            // First toggle begins creation; second toggle while in flight does not start a duplicate create.
            #expect(f.controller.frameBeginDockCreation(at: .right) == true)
            #expect(f.controller.frameBeginDockCreation(at: .right) == false)
            f.controller.frameFinishDockCreation(at: .right, workspace: "k0")
            f.frame()
            #expect(f.state.docks.dock(at: .right)?.workspace == "k0")
            #expect(f.state.docks.dock(at: .right)?.hidden == true, "second toggle during create should land hidden")
            #expect(f.shown == ["k1"])
        }
    }

    /// `keepsWorkspaceViewVisible` protects both the open right dock and the stage from delayed `PanePaintHold`
    /// withdrawal when focus moves between them, and stops protecting the dock once hidden.
    @Test func keepsWorkspaceViewVisibleProtectsOpenRightDockAndReleasesWhenHidden() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }
            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.controller.dockWorkspace("k0", at: .right)
            f.frame()

            let dockView = try #require(f.controller.parked["k0"]?.contentView)
            let stageView = try #require(f.controller.content?.contentView)
            #expect(f.controller.keepsWorkspaceViewVisible(dockView))
            #expect(f.controller.keepsWorkspaceViewVisible(stageView))

            f.controller.toggleDock(.right, cwd: nil)
            f.frame()
            #expect(!f.controller.keepsWorkspaceViewVisible(dockView))
        }
    }

    /// `ClassicMigrationPlan.Window` decodes an optional Classic Dock workspace (and stays backwards-compatible when
    /// an older daemon omits the `dock` key).
    @Test func classicMigrationPlanWindowDecodesOptionalDock() throws {
        let withDock = Data("""
        {
          "selected_key": "ws-1",
          "workspaces": [],
          "dock": {
            "name": "Dock",
            "working_directory": "/work/app",
            "layout": {"pane": {"tabs": [{"working_directory": "/work/app", "title": "lazygit"}], "selected_tab": 0}},
            "left_out_panels": false,
            "key": "dock:win-1",
            "pinned": false
          }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(ClassicMigrationPlan.Window.self, from: withDock)
        #expect(decoded.dock?.key == "dock:win-1")
        #expect(decoded.dock?.name == "Dock")
        #expect(decoded.dock?.workingDirectory == "/work/app")

        let withoutDock = Data(#"{"workspaces":[]}"#.utf8)
        let legacy = try JSONDecoder().decode(ClassicMigrationPlan.Window.self, from: withoutDock)
        #expect(legacy.dock == nil)
    }

    // MARK: - Dock rim

    /// An edge-held dock (what Cmd-Opt-B opens) draws a hairline rim with rounded corners and no shadow; the
    /// Floating look keeps its shadow; the stage and a view leaving the frame draw plainly (cmux#74660).
    @Test func edgeDockDrawsBorderWithoutShadowAndStageStaysPlain() throws {
        let view = NSView()
        view.applyDockedWorkspaceChrome(floating: false, docked: true)
        let layer = try #require(view.layer)
        #expect(layer.borderWidth == 0)
        #expect(rim(of: view) != nil)
        #expect(layer.cornerRadius > 0)
        #expect(layer.shadowOpacity == 0)

        view.applyDockedWorkspaceChrome(floating: true)
        #expect(layer.borderWidth == 0)
        #expect(rim(of: view) != nil)
        #expect(layer.shadowOpacity > 0)

        view.applyDockedWorkspaceChrome(floating: false)
        #expect(rim(of: view) == nil)
        #expect(layer.borderWidth == 0)
        #expect(layer.cornerRadius == 0)
        #expect(layer.shadowOpacity == 0)

        let stage = NSView()
        stage.applyDockedWorkspaceChrome(floating: false, docked: false)
        #expect(stage.layer?.borderWidth == 0)
    }

    /// The window frame's lookup: the right edge dock gets the rim, a Floating dock its shadow, the stage nothing.
    @Test func dockChromeFollowsTheWindowDocks() throws {
        var docks = WindowDocks()
        docks.dock("right", at: .right)
        docks.dock("float", at: .left, mode: .overlay)
        let right = NSView(), float = NSView(), stage = NSView()
        right.applyDockedWorkspaceChrome(workspace: "right", in: docks)
        float.applyDockedWorkspaceChrome(workspace: "float", in: docks)
        stage.applyDockedWorkspaceChrome(workspace: "stage", in: docks)
        #expect(right.layer?.borderWidth == 0 && right.layer?.shadowOpacity == 0 && rim(of: right) != nil)
        #expect(float.layer?.borderWidth == 0 && (float.layer?.shadowOpacity ?? 0) > 0 && rim(of: float) != nil)
        #expect(stage.layer?.borderWidth == 0 && rim(of: stage) == nil)
    }

    // MARK: - Left sidebar exclusion & stage selection

    /// A docked workspace never appears as a row in the left sidebar while open or after Cmd-Opt-B hides it;
    /// displacing or undocking returns it to the sidebar.
    @Test func dockedWorkspaceStaysHiddenFromLeftSidebarAcrossShowHideUndockAndDisplacement() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }
            AppActions.bind(f.services)
            let registry = f.services.registry

            #expect(f.model.allWorkspaces.map(\.id.rawValue).contains("k0"))

            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.controller.dockWorkspace("k0", at: .right)
            f.frame()
            #expect(!f.model.allWorkspaces.map(\.id.rawValue).contains("k0"), "open right dock should not list in left sidebar")
            #expect(f.model.allWorkspaces.map(\.id.rawValue) == ["k1", "k2", "k3"])

            // Cmd-Opt-B hides the right dock; it must stay absent from the left sidebar (including after resync).
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.state.docks.dock(at: .right)?.hidden == true)
            #expect(!f.model.allWorkspaces.map(\.id.rawValue).contains("k0"), "hidden right dock should stay out of left sidebar")
            f.controller.sidebar.resync()
            #expect(!f.model.allWorkspaces.map(\.id.rawValue).contains("k0"), "sidebar resync should not re-add docked workspace")
            #expect(f.services.autoArchiveShownWorkspaces().contains("k0"), "hidden dock stays protected from auto-archive")

            // Cmd-Opt-B opens it again; still absent from the left sidebar.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.shown == ["k0", "k1"])
            #expect(!f.model.allWorkspaces.map(\.id.rawValue).contains("k0"))

            // Displacing k0 on the right edge with k2 returns k0 to the sidebar and hides k2 (W1).
            f.controller.dockWorkspace("k2", at: .right)
            f.frame()
            #expect(f.model.allWorkspaces.map(\.id.rawValue).contains("k0"), "displaced dock should return to left sidebar")
            #expect(!f.model.allWorkspaces.map(\.id.rawValue).contains("k2"), "newly docked workspace should leave left sidebar")

            // Undocking k2 returns it to the sidebar.
            #expect(f.controller.undockWorkspace("k2", show: false))
            f.frame()
            #expect(f.model.allWorkspaces.map(\.id.rawValue).contains("k2"), "undocked workspace should return to left sidebar")
        }
    }

    /// Focusing the Dock keeps the stage row highlighted in the left sidebar, steps from the stage workspace
    /// (never jumping to index 0), skips the Dock in last-used recency, and lets activating the highlighted stage
    /// row (e.g. Cmd-1..9) move focus back out of the Dock.
    @Test func focusingDockKeepsStageHighlightedAndAllowsSidebarNavigationBack() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }
            AppActions.bind(f.services)
            let registry = f.services.registry

            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.controller.dockWorkspace("k0", at: .right)
            f.frame()

            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.state.workspaceID == "k0")
            #expect(f.model.selectedItem == .workspace(WorkspaceID("k1")), "focusing the dock should keep stage selected in sidebar")
            #expect(f.services.autoArchiveShownWorkspaces().contains("k1"), "stage stays protected from auto-archive while dock has focus")
            #expect(NewWorkspacePlacements.rule(for: f.state.id, in: f.services.windows).current == "k1", "Cmd-N anchor should be stage k1, not the focused dock")
            #expect(!NewWorkspacePlacements.lists("k0", in: f.state.id, windows: f.services.windows), "docked workspace should not block new-workspace anchor wait")

            // Stepping forward from the focused Dock steps from stage k1 -> k2, and lastUsed skips the Dock (k2 -> k1).
            SidebarNavigation.step(by: 1, f.services)
            f.frame()
            #expect(f.state.workspaceID == "k2")
            #expect(f.state.lastUsedWorkspace == "k1", "lastUsedWorkspace should skip docked k0 and return prior stage k1")
            #expect(f.shown == ["k0", "k2"])

            // Focus the Dock again, then activate the already-highlighted stage row k2 to return focus.
            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            #expect(f.state.workspaceID == "k0")
            #expect(f.model.selectedItem == .workspace(WorkspaceID("k2")))

            SidebarNavigation.activate(.workspace(WorkspaceID("k2")), in: f.controller, f.services)
            f.frame()
            #expect(f.state.workspaceID == "k2", "activating the highlighted stage row should move focus back from the dock")
        }
    }

    /// A pending dock reservation never shows a stand-in row in the left sidebar, leaving a space while focused
    /// in the Dock remembers the stage workspace, and closing the stage skips the hidden Dock during selection repair.
    @Test func pendingDockRowSpaceMemoryAndSelectionRepairStayClean() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }

            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.controller.dockWorkspace("k0", at: .right)
            f.frame()

            // Pending dock reservation hides any stand-in row immediately before drain.
            let pendingID = "pending-dock-ws"
            f.controller.dockState.reserve(pendingID, at: .left)
            PendingWorkspaceRows.shared.add(creating: pendingID, window: f.state.id,
                                            machine: MachineID(f.services.machines.local.machineID),
                                            name: "Dock", opensPage: false, slot: nil, byDefault: nil)
            defer {
                f.controller.dockState.cancelReservation(pendingID)
                PendingWorkspaceRows.shared.remove(pendingID)
            }
            f.frame()
            #expect(f.state.dockedWorkspaceIDs.contains(pendingID))
            #expect(!f.model.allWorkspaces.map(\.id.rawValue).contains(pendingID), "pending dock should not render a sidebar row")

            // Leaving a space while focused in the Dock remembers the stage workspace (k1), not the Dock (k0).
            f.services.windows.show(workspaceID: "k0", in: f.state, from: .thisWindow)
            f.frame()
            #expect(f.state.workspaceID == "k0")
            let defaultRoom = f.state.profileID
            f.state.enterProfile(ProfileID(rawValue: "other-space"))
            #expect(f.state.profileWorkspaces[defaultRoom] == "k1")
            f.state.enterProfile(defaultRoom)

            // Hiding the Dock and removing the active stage workspace repairs selection to a free workspace, never the hidden Dock.
            f.controller.toggleDock(.right, cwd: nil)
            f.frame()
            #expect(f.state.workspaceID == "k1")
            f.services.windows.transition { $0.reconcile(live: ["k0", "k2", "k3"], dead: ["k1"], fallbackWindow: f.state.id) }
            f.frame()
            #expect(f.state.workspaceID != "k0", "selection repair should skip a hidden docked workspace when free workspaces exist")
            #expect(f.state.workspaceID == "k2" || f.state.workspaceID == "k3")
        }
    }

    /// Another window sharing the same space never lists this window's docked workspace as a guest, and
    /// focusing a Dock created in another space does not yank the window back to that space.
    @Test func dockedWorkspaceIsExcludedFromSharedSpacesAndKeepsCurrentSpaceOnFocus() async throws {
        try await WindowDockWindowTests.withDocks {
            let services = try GatherWindowsTests.services()
            defer { GatherWindowsTests.closeAll(services) }
            // k0, k1 live in room0; k2, k3 live in room1. `here` holds k2 in room1 so switching `here` to room1 keeps `there` open.
            let here = try GatherWindowsTests.open(["k0", "k1", "k2"], services)
            let there = try GatherWindowsTests.open(["k3"], services)
            services.windows.switchProfile(GatherWindowsTests.rooms[0], in: there.state)
            #expect(services.windows.registry.value.isGuest("k0", in: there.state.id))

            // Docking k0 in `here` removes it from `there`'s shared guests immediately.
            services.windows.show(workspaceID: "k1", in: here.state, from: .thisWindow)
            here.dockWorkspace("k0", at: .right)
            #expect(!services.windows.registry.value.isGuest("k0", in: there.state.id), "docked workspace leaked as a guest into another window")
            #expect(services.windows.registry.value.isGuest("k1", in: there.state.id))

            // Switching `here` to room1 and focusing its Dock (whose workspace lives in room0) keeps `here` on room1,
            // and a subsequent reconcile keeps focus in the Dock instead of stealing it back to room1's stage.
            services.windows.switchProfile(GatherWindowsTests.rooms[1], in: here.state)
            #expect(here.state.profileID == GatherWindowsTests.rooms[1])
            services.windows.select("k0", in: here.state)
            #expect(here.state.profileID == GatherWindowsTests.rooms[1], "focusing the dock switched the window's space")
            services.windows.reconcileMembership()
            #expect(here.state.workspaceID == "k0", "reconcile stole focus out of cross-space dock")
            #expect(here.state.profileID == GatherWindowsTests.rooms[1])

            // Undocking k0 returns it to `there`'s shared guests.
            #expect(here.undockWorkspace("k0", show: false))
            #expect(services.windows.registry.value.isGuest("k0", in: there.state.id), "undocked workspace did not return to shared space")

            // If a window's only surviving workspace is a docked workspace in another space (room0),
            // removing its last free workspace in room1 falls back to room0 and selects k0 rather than nil.
            here.dockWorkspace("k0", at: .right)
            services.windows.select("k2", in: here.state)
            #expect(here.state.profileID == GatherWindowsTests.rooms[1] && here.state.workspaceID == "k2")
            services.windows.transition { $0.reconcile(live: ["k0"], dead: ["k1", "k2", "k3"], fallbackWindow: here.state.id) }
            #expect(here.state.profileID == GatherWindowsTests.rooms[0], "lone surviving dock in another space should trigger space fallback")
            #expect(here.state.workspaceID == "k0", "lone surviving dock should be selected instead of nil")
        }
    }
}
