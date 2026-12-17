public import CmuxNextActions
import CmuxNextLayout

/// The window frame's dock actions (plans/cmux-next/docked-workspace-DESIGN.md): Dock Workspace
/// Left/Right/Top/Bottom, Undock Workspace, Float Docked Workspace, Toggle Left/Right/Top/Bottom Dock and Toggle
/// Dock Corners, and the window dock's (user 2026-11-05) Show/Hide Chief (Cmd-I) and its system-wide key, Move Pane to Dock, Move Dock to
/// Left/Right/Top/Bottom, Show/Hide Dock, Show/Hide Dock Tab Bar and Focus Dock. Home never docks as a workspace
/// (user 2026-11-06): Dock Workspace on Home docks the Chief panel (a Chief-only pane, never over Home), and Undock
/// floats it again. Every entry point (palette,
/// keyboard, CLI verb, MCP, `action.run`) ends in one ``WindowDockFrame`` operation, which changes window view
/// state in this turn: no await, no daemon round trip (a dock on an empty edge, Move Pane to Dock with no dock and
/// Show/Hide Chief with no Home yet make their workspace in tracked background work). Off (Debug Settings
/// `window.dockedWorkspaces`), every one leaves the palette and menus and its key does nothing; only a CLI or
/// MCP run is answered, with that reason (`ActionRegistry.addSettingOffReason`).
@MainActor
public struct WindowDockActions {
    let host: any WindowDockHost

    /// The actions that exist only while `window.dockedWorkspaces` is on.
    static let actionIDs: Set<ActionID> = [
        "workspace.dockLeft", "workspace.dockRight", "workspace.dockTop", "workspace.dockBottom",
        "window.toggleDockLeft", "window.toggleDockRight", "window.toggleDockTop", "window.toggleDockBottom",
        "workspace.undock", "workspace.toggleDockFloating", "window.toggleDockOrientation",
        "home.openChiefDock", "home.undockChief", "home.showHideChiefFromAnyApp", "window.movePaneToDock",
        "window.dockEdgeLeft", "window.dockEdgeRight", "window.dockEdgeTop", "window.dockEdgeBottom",
        "window.toggleDock", "window.toggleDockTabBar", "window.focusDock",
    ]

    /// - Parameter host: The app's windows, Home and tab moves (`AppServices`).
    /// Chief is off (Settings > General > Work Style: Terminals): Show/Hide Chief and the any-app Chief key refuse.
    let chiefOff: @MainActor () -> Bool
    public init(host: any WindowDockHost, chiefOff: @escaping @MainActor () -> Bool = { false }) { self.host = host; self.chiefOff = chiefOff }

    /// Binds every dock action into `registry`.
    public func bind(into registry: ActionRegistry) {
        bindDockedWorkspaces(into: registry)
        bindWindowDock(into: registry)
        registry.addSettingOffReason(Self.actionIDs) {
            LayoutTunables.dockedWorkspaces.value ? nil : RefusalStrings.dockedWorkspacesOff
        }
    }

    /// A link clicked in the Chief (the open-workspace indicator: a workspace, tab or subagent link, or a subagent
    /// pill): with `home.chiefDock.openBeside` on (off by default, cmux#45889: a link opens only its target), `frame` (the window showing Home) arms its Chief panel, so the
    /// workspace the link shows opens with the Chief floating over it (user 2026-11-06), the workspace's layout
    /// untouched. Only this path opens the panel by itself: a workspace opened any other way shows no Chief. A link
    /// that shows nothing else in this window (a tab right of Home, another window) leaves the arm to lapse.
    public func chiefLinkWillOpen(in frame: (any WindowDockFrame)?) {
        guard host.chiefDockOpensBeside, let frame, let shown = frame.frameShownWorkspaceID, frame.frameHome == shown else { return }
        frame.armChiefPanel()
    }

    private func bindDockedWorkspaces(into registry: ActionRegistry) {
        let host = host
        let edges: [(DockEdge, ActionID, ActionID)] = [
            (.left, "workspace.dockLeft", "window.toggleDockLeft"), (.right, "workspace.dockRight", "window.toggleDockRight"),
            (.top, "workspace.dockTop", "window.toggleDockTop"), (.bottom, "workspace.dockBottom", "window.toggleDockBottom"),
        ]
        for (edge, dock, toggle) in edges {
            registry.bindEffect(dock) { invocation in
                guard let (id, frame) = Self.owner(invocation, host) else { return .refused(RefusalStrings.noWorkspaceToActOn) }
                // Home is the Chief's own place: its Chief docks as a Chief-only pane instead (never Home's other panes).
                if id == frame.frameHome { frame.dockChiefPanel(at: edge) } else { frame.dockWorkspace(id, at: edge) }
                return .done
            }
            // cmux#74660: Option-Command-B defaults to Toggle Right Dock immediately (matching the Rust action
            // catalog so the key and View menu item work before and after the FFI re-pin, while user overrides win).
            let defaultKey: Shortcut? = edge == .right ? Shortcut("b", modifiers: [.command, .option]) : nil
            registry.bindEffect(toggle, shortcut: defaultKey) { invocation in
                guard let frame = host.dockFrame(invocation) else { return .refused(RefusalStrings.noWindowOpen) }
                if let work = frame.toggleDock(edge, cwd: invocation["cwd"]?.stringValue) { registry.track(work) }
                return .done
            }
            ActionTargetTitles.setPaletteState(toggle, in: registry) {
                LayoutTunables.dockedWorkspaces.value && host.dockActiveFrame?.frameDocks.dock(at: edge)?.hidden == false
            }
        }
        registry.bindEffect("workspace.undock") { invocation in
            guard let (id, frame) = Self.owner(invocation, host) else { return .refused(RefusalStrings.noWorkspaceToActOn) }
            if id == frame.frameHome { return frame.floatChiefPanel() ? .done : .refused(RefusalStrings.workspaceNotDocked) }
            // A person sees it on the stage; automation never moves the view (socket focus policy).
            guard frame.undockWorkspace(id, show: invocation.origin == .user) else { return .refused(RefusalStrings.workspaceNotDocked) }
            return .done
        }
        registry.bindEffect("workspace.toggleDockFloating") { invocation in
            guard let (id, frame) = Self.owner(invocation, host) else { return .refused(RefusalStrings.noWorkspaceToActOn) }
            guard frame.toggleDockFloating(id) != nil else { return .refused(RefusalStrings.workspaceNotDocked) }
            return .done
        }
        registry.bindEffect("window.toggleDockOrientation") { invocation in
            Self.withFrame(invocation, host) { $0.toggleDockOrientation() }
        }
    }

    private func bindWindowDock(into registry: ActionRegistry) {
        let host = host, chiefOff = chiefOff
        registry.bindEffect("home.openChiefDock") { invocation in
            guard let frame = host.dockFrame(invocation) else { return .refused(RefusalStrings.noWindowOpen) }
            return Self.openChiefDock(in: frame, host, registry, origin: invocation.origin, chiefOff: chiefOff())
        }
        // Undock Chief (cmux#37372): a docked Chief panel floats again over the stage, shown.
        registry.bindEffect("home.undockChief") { invocation in
            guard let frame = host.dockFrame(invocation) else { return .refused(RefusalStrings.noWindowOpen) }
            return frame.undockChiefPanel() ? .done : .refused(RefusalStrings.chiefNotDocked)
        }
        // Show/Hide Chief from Any App (Option-Shift-Space): the floating Chief (its own window over every app) shows
        // or hides where the person is, cmux staying behind. Else cmux comes forward; a Chief already showing there
        // takes the keys, else Show/Hide Chief runs (it hides the panel only when cmux was in front).
        registry.bindEffect("home.showHideChiefFromAnyApp") { invocation in
            if chiefOff() { return .refused(RefusalStrings.chiefOff) } // Terminal-First: the global key never brings Chief back
            if !host.chiefHomeIsClassic, let frame = host.dockFrame(invocation), frame.frameChiefPanel.dockedEdge == nil,
               frame.toggleChiefPanel() { return .done }
            let wasBehind = host.chiefBringAppForward()
            guard let frame = host.dockFrame(invocation) else { return .refused(RefusalStrings.noWindowOpen) }
            if wasBehind, frame.frameChiefPanelShown { frame.frameFocusChiefPanel(); return .done }
            return Self.openChiefDock(in: frame, host, registry, origin: invocation.origin)
        }
        registry.bindEffect("window.movePaneToDock") { invocation in
            guard let source = host.dockPaneWorkspace(invocation) else { return .refused(RefusalStrings.noPaneForDock) }
            guard let frame = host.dockFrame(owning: source) else { return .refused(RefusalStrings.noWindowOpen) }
            return Self.movePane(invocation, from: source, in: frame, host, registry)
        }
        let edges: [(ActionID, DockEdge)] = [("window.dockEdgeLeft", .left), ("window.dockEdgeRight", .right),
                                             ("window.dockEdgeTop", .top), ("window.dockEdgeBottom", .bottom)]
        for (id, edge) in edges {
            registry.bindEffect(id) { invocation in
                Self.withDock(invocation, host) { $0.moveTargetDock(to: edge) }
            }
        }
        registry.bindEffect("window.toggleDock") { invocation in
            Self.withDock(invocation, host) { $0.toggleTargetDock() != nil }
        }
        ActionTargetTitles.setPaletteState("window.toggleDock", in: registry) {
            LayoutTunables.dockedWorkspaces.value && host.dockActiveFrame?.targetDock?.hidden == false
        }
        registry.bindEffect("window.toggleDockTabBar") { invocation in
            Self.withDock(invocation, host) { $0.toggleTargetDockTabBar() != nil }
        }
        ActionTargetTitles.setPaletteState("window.toggleDockTabBar", in: registry) {
            LayoutTunables.dockedWorkspaces.value && host.dockActiveFrame?.targetDock?.hidesTabBar == false
        }
        registry.bindEffect("window.focusDock") { invocation in
            // A focus command: it moves the focus inside the window, never the app's (socket focus policy).
            Self.withDock(invocation, host) { $0.focusTargetDock() }
        }
    }

    /// Show/Hide Chief (Cmd-I) in `frame`: the Chief panel hides when it shows, else it opens (floating, or docked
    /// when the person docked it) and its message box takes the keys. It always shows the Chief (David Beyer, Nov 20:
    /// "Show Chief" did not show it unless he went to Home): on the Chief's page (Home) the Chief's own conversation
    /// opens (`home.openChief`), not the last chat; with no Home yet, Home is made in tracked background work and the
    /// Chief opens over the workspace the window shows (its page only in a window that shows nothing). Classic Home
    /// has no Home workspace: Go to Home runs instead.
    private static func openChiefDock(in frame: any WindowDockFrame, _ host: any WindowDockHost, _ registry: ActionRegistry,
                                      origin: ActionOrigin, chiefOff: Bool = false) -> ActionEffect {
        guard !chiefOff else { return .refused(RefusalStrings.chiefOff) } // Terminal-First (Work Style: Terminals)
        guard !host.chiefHomeIsClassic else {
            return host.chiefShowHome() ? .done : .refused(RefusalStrings.chiefDockUnavailable, quiet: true)
        }
        if frame.toggleChiefPanel() { return .done }
        if let home = frame.frameHome ?? host.chiefHome(in: frame.frameWindowID) {
            if frame.frameShownWorkspaceID != home { frame.frameShow(home, thisWindow: true) }
            _ = registry.perform("home.openChief", invocation: ActionInvocation(origin: origin))
            host.chiefFocusComposer()
            return .done
        }
        // task-owner: one Home for this window (one daemon round trip), then the Chief shows; nothing to show before it.
        registry.track(Task { [weak frame] in
            guard let frame, let made = await host.chiefMakeHome(in: frame.frameWindowID) else {
                return ActionWorkFailure(RefusalStrings.chiefDockUnavailable)
            }
            if frame.toggleChiefPanel() { return nil }
            frame.frameShow(made, thisWindow: true)
            host.chiefFocusComposer()
            return nil
        })
        return .done
    }

    /// Move Pane to Dock: the pane's tabs move, in order, into the target dock's workspace (its focused pane, as a
    /// tab dragged onto it lands), and the dock shows; with no dock, they move into a new workspace that docks at
    /// `home.chiefDock.edge`. The tabs drag back out as from any pane. Refused for a pane that is in a dock
    /// already, or when the dock's workspace is gone.
    private static func movePane(_ invocation: ActionInvocation, from source: String, in frame: any WindowDockFrame,
                                 _ host: any WindowDockHost, _ registry: ActionRegistry) -> ActionEffect {
        guard !frame.frameDocks.isDocked(source) else { return .refused(RefusalStrings.paneAlreadyInDock) }
        if let dock = frame.targetDock {
            guard host.dockMovePane(invocation, into: dock.workspace) else { return .refused(RefusalStrings.dockWorkspaceGone) }
            _ = frame.frameDocks.reveal(dock.workspace)
            frame.frameDidChange()
            return .done
        }
        let edge = host.chiefDockEdge
        // task-owner: the pane's moves into a new workspace (bounded by the daemon's replies), then the dock.
        registry.track(Task { [weak frame] in
            guard let made = await host.dockMovePaneToNewWorkspace(invocation) else { return ActionWorkFailure(RefusalStrings.dockWorkspaceGone) }
            frame?.frameClaim(made)
            frame?.frameDockWhenReported(made, at: edge)
            return nil
        })
        return .done
    }

    /// The targeted workspace (default: the focused one) and the open window that lists it.
    private static func owner(_ invocation: ActionInvocation, _ host: any WindowDockHost) -> (String, any WindowDockFrame)? {
        guard let id = host.dockTargetWorkspace(invocation), let frame = host.dockFrame(owning: id) else { return nil }
        return (id, frame)
    }

    /// Runs `body` on the targeted window (default: the active one).
    private static func withFrame(_ invocation: ActionInvocation, _ host: any WindowDockHost,
                                  _ body: (any WindowDockFrame) -> Void) -> ActionEffect {
        guard let frame = host.dockFrame(invocation) else { return .refused(RefusalStrings.noWindowOpen) }
        body(frame)
        return .done
    }

    /// Runs `body` on the targeted window; refused when it has no dock (`body` answers false).
    private static func withDock(_ invocation: ActionInvocation, _ host: any WindowDockHost,
                                 _ body: (any WindowDockFrame) -> Bool) -> ActionEffect {
        guard let frame = host.dockFrame(invocation) else { return .refused(RefusalStrings.noWindowOpen) }
        return body(frame) ? .done : .refused(RefusalStrings.windowHasNoDock)
    }
}
