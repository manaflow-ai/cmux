import CmuxNextAppCore
import AppKit
import CmuxNextActions
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextLayout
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

    @Test func rightDockSlidesAtFullWidthAndReversesFromItsCurrentFrame() async throws {
        try await WindowDockWindowTests.withDocks {
            let f = try await Fixture(keys: WindowDockWindowTests.keys, tree: WindowDockWindowTests.tree())
            defer { f.close() }
            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.frame()
            f.controller.dockWorkspace("k0", at: .right)
            let dock = try #require(f.controller.parked["k0"]?.contentView)
            let open = dock.frame
            let host = f.controller.root.contentHost
            let animation = f.controller.root.rightDockMotion.animation
            f.controller.toggleDock(.right, cwd: nil)
            guard Motion.sidebar.canAnimate(in: host), Motion.sidebar.duration(.disappear, in: host.window) > 0 else {
                #expect(dock.isHidden && !animation.isRunning)
                return
            }
            try #require(animation.isRunning)
            _ = animation.motionStep(Motion.sidebar.duration(.disappear, in: host.window) / 2)
            let halfway = dock.frame
            #expect(!dock.isHidden && halfway.width == open.width)
            #expect(halfway.minX > open.minX && halfway.minX < host.bounds.maxX)
            // Placement rounds both edges to whole points, while the design gap can be fractional.
            let stage = try #require(f.controller.content?.contentView)
            #expect(abs(halfway.minX - stage.frame.maxX - WindowController.multiViewGap) <= 0.5)
            f.controller.toggleDock(.right, cwd: nil)
            #expect(dock.frame == halfway)
            _ = animation.motionStep(Motion.sidebar.duration(.appear, in: host.window) / 2)
            #expect(dock.frame.minX < halfway.minX && dock.frame.minX > open.minX)
            animation.motionSettle()
            #expect(dock.frame == open && !dock.isHidden)
            f.controller.toggleDock(.right, cwd: nil)
            animation.motionSettle()
            #expect(dock.isHidden && f.controller.content?.contentView.frame == host.bounds)
        }
    }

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
            f.controller.frameDockWhenReported("k0", at: .right, hidden: true, isSidebarPanel: false)
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()

            #expect(f.state.docks.dock(at: .right)?.workspace == "k0")
            #expect(f.state.docks.dock(at: .right)?.hidden == true)
            #expect(f.shown == ["k1"], "hidden right dock should not appear on screen by default: \(f.shown)")
            #expect(registry.action(for: "window.toggleDockRight")?.paletteState?() == false)

            // First Cmd-Opt-B opens the right dock on the right edge beside the stage.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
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
            f.controller.root.rightDockMotion.animation.motionSettle()
            #expect(f.state.docks.dock(at: .right)?.hidden == true)
            #expect(f.shown == ["k1"])
            #expect(registry.action(for: "window.toggleDockRight")?.paletteState?() == false)

            #expect(!host.subviews.contains { $0.identifier == handle.identifier })

            // Third Cmd-Opt-B opens it again.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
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
            f.controller.root.rightDockMotion.animation.motionSettle()
            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
            try #require(f.state.workspaceID == "k0")

            // 1. Keyboard/user close while focused on the right dock.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
            #expect(f.state.docks.dock(at: .right)?.hidden == true)
            #expect(f.state.workspaceID == "k1")
            #expect(f.shown == ["k1"])

            // 2. CLI close (`allowsViewChange: false`) while focused on the right dock.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
            try #require(f.state.workspaceID == "k0")
            ActionRunScope.$current.withValueInTask(ActionRunScope(origin: .cli, allowsViewChange: false)) {
                #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .cli)))
            }
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
            #expect(f.state.docks.dock(at: .right)?.hidden == true, "CLI toggle did not hide focused right dock")
            #expect(f.state.workspaceID == "k1")
            #expect(f.shown == ["k1"])

            // 3. Even if `stageWorkspaceID` was cleared to nil while focused on the right dock, closing falls back
            // to a listed non-docked workspace instead of trapping the dock open.
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            #expect(registry.perform("window.focusDock", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
            f.state.stageWorkspaceID = nil
            #expect(registry.perform("window.toggleDockRight", invocation: ActionInvocation(origin: .user)))
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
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
            f.controller.root.rightDockMotion.animation.motionSettle()

            @MainActor func listed() -> Set<String> {
                SidebarRowSection.listed(["k0", "k1"], in: SidebarBridge.passSections(f.services, window: f.state).0)
            }
            #expect(listed() == ["k0", "k1"])

            // First toggle begins creation; second toggle while in flight does not start a duplicate create.
            #expect(f.controller.frameBeginDockCreation(at: .right) == true)
            #expect(f.controller.frameBeginDockCreation(at: .right) == false)
            f.controller.frameFinishDockCreation(at: .right, workspace: "k0")
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
            #expect(f.state.docks.dock(at: .right)?.workspace == "k0")
            #expect(f.state.docks.dock(at: .right)?.hidden == true, "second toggle during create should land hidden")
            #expect(f.shown == ["k1"])
            #expect(listed() == ["k1"])
            _ = f.controller.toggleDock(.right, cwd: nil)
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
            #expect(f.shown == ["k0", "k1"])
            #expect(listed() == ["k1"])

            let record = try #require(f.services.windows.registry.value.record(f.state.id, state: f.state, order: 0))
            let saved = try JSONEncoder().encode(record)
            f.state.docks = WindowDocks(record: try JSONDecoder().decode(WindowRecord.self, from: saved))
            #expect(listed() == ["k1"])
            #expect(f.controller.undockWorkspace("k0", show: false))
            #expect(listed() == ["k0", "k1"])
            f.controller.dockWorkspace("k0", at: .right)
            #expect(listed() == ["k0", "k1"], "manually docked workspaces keep their rows")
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
            f.controller.root.rightDockMotion.animation.motionSettle()

            let dockView = try #require(f.controller.parked["k0"]?.contentView)
            let stageView = try #require(f.controller.content?.contentView)
            #expect(f.controller.keepsWorkspaceViewVisible(dockView))
            #expect(f.controller.keepsWorkspaceViewVisible(stageView))

            f.controller.toggleDock(.right, cwd: nil)
            f.frame()
            f.controller.root.rightDockMotion.animation.motionSettle()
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
}
