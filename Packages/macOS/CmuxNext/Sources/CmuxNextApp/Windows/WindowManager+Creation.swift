import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextTabs

// Creating workspaces and windows. A window exists only while it owns a
// workspace, so a new window is never opened empty: the workspace is
// claimed for its window before the create command is sent, and reconcile
// opens (or fills) that window in the same step that first mirrors the
// workspace, whichever of the command reply and the daemon delta comes
// first.
extension WindowManager {
    /// Creates a workspace with one terminal on `daemon` (default: the local
    /// daemon), placed in window `windowID` when given (see `claimNew`).
    /// Returns its id.
    func createWorkspace(cwd: String? = nil, on daemon: DaemonService? = nil, into windowID: String? = nil,
                         frame: CGRect? = nil, newTabPage: Bool = false, inputToken: String? = nil, profile: ProfileID? = nil) async -> String? {
        let daemon = daemon ?? services.daemon
        var spawn = WorkspaceSpawn(cwd: cwd, newTabPage: newTabPage)
        (spawn.inputToken, spawn.profile) = (inputToken, profile)
        do {
            return try await createWorkspace(spawn, on: daemon, into: windowID, frame: frame)
        } catch {
            daemon.logger.error("create workspace failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// New workspace, on the New Tab page, in `state`'s window when it is
    /// open, else in a new window (the app has no open window: Dock, CLI, menu).
    /// `slot` places it in that window's sidebar once it is reported.
    func newWorkspace(in state: WindowState?, on daemon: DaemonService? = nil, at slot: WorkspaceSlot? = nil) {
        if let daemon, let device = services.machines.studio(daemon) { device.create(in: state?.id); return }
        let target = targetWindow(preferring: state?.id)
        var spawn = WorkspaceSpawn(newTabPage: true)
        spawn.slot = slot
        Task { [services] in
            do {
                _ = try await createWorkspace(spawn, on: daemon, into: target)
            } catch {
                (daemon ?? services.daemon).logger.error("create workspace failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// New window with a new workspace. Returns the window id right away;
    /// the window opens once the daemon reports the workspace.
    @discardableResult
    /// `holdingKeysFrom`: Cmd-Shift-N's window; keys typed there meanwhile go to the new page (cx-kql5h).
    /// `space`: the window opens on that space (a window is a view of a space, as in Arc), its first workspace pinned there.
    /// `preparing`: makes `space` first (New Window's own space, `RoomHandlers.create`); the keys are held from the call on.
    func newWindow(frame: CGRect? = nil, space: ProfileID? = nil, holdingKeysFrom keyWindow: NSWindow? = nil,
                   preparing: (@MainActor () async throws -> Void)? = nil) -> String {
        let windowID = UUID().uuidString.lowercased(), input = services.keyRouter.newTabInputCoordinator
        let keys = input.beginIncoming(in: keyWindow, followsNewWindow: true)
        if let space, preparing == nil { state(for: windowID).enterProfile(space) }
        Task { [services] in
            if let preparing {
                do { try await preparing() } catch { input.endIncoming(keys, pageMade: false); return services.daemon.logger.error("new window failed: \(String(describing: error), privacy: .public)") }
                if let space { state(for: windowID).enterProfile(space) }
            }
            let made = await createWorkspace(into: windowID, frame: frame, newTabPage: true, inputToken: keys, profile: space)
            input.endIncoming(keys, pageMade: made != nil); withExtendedLifetime(services) {}
        }
        return windowID
    }

    /// Dock click, Show cmux, an open of the running app (a launcher, `open -a`, a hand-off): a window it has comes forward, else the
    /// last closed one, else one new window, never a second while it opens (Leo 2026-11-11: "double clicking from [a launcher], caused this").
    func reopenOrCreateWindow() {
        if let shown = active {
            if NSApp.isHidden { NSApp.unhide(nil) }
            return bringToFront(shown, intent: .reopen)
        }
        guard !reopenClosedWindow(), !reopenCreating else { return }
        reopenCreating = true; Task { _ = await createWorkspace(into: UUID().uuidString.lowercased(), newTabPage: true); reopenCreating = false }
    }

    /// `preferred` when open (the launch window is, before the restore: `awaitsRestore`; dogfood gate v2.2.3), else the active window: a closed or
    /// unknown id never opens a second window (Leo 2026-11-16: "Why that open up a new space actually?"). Only nil asks for a new window id.
    func targetWindow(preferring preferred: String?) -> String {
        let opens = { (id: String) in self.registry.value.window(id)?.isOpen == true || self.awaitsRestore(id) }
        return preferred.flatMap { opens($0) ? $0 : active.map(\.state.id).flatMap { opens($0) ? $0 : nil } } ?? UUID().uuidString.lowercased()
    }

    /// The launch window before the restore applied the saved registry (`restored`, set in that turn) or gave
    /// up: a claim for it waits for the restore's reconcile, as an earlier one writes a registry the restore replaces.
    func awaitsRestore(_ windowID: String) -> Bool {
        windowID == launchWindowID && !restored && !restoreGaveUp
    }

    /// The launch window took its saved window's id (`adoptLaunchWindow`): what was asked for under the old id goes with it.
    func launchWindowAdopted(from old: String, as new: String) {
        guard old != new else { return }
        registry.closeSelection.renamed(window: old, to: new)
        for (id, window) in claims.pending where window == old { claims.pending[id] = new }
        for (id, placement) in pendingPlacements where placement.window == old { pendingPlacements[id]?.window = new }
        if let frame = pendingFrames.removeValue(forKey: old) { pendingFrames[new] = frame }
        if behindWindows.remove(old) != nil { behindWindows.insert(new) }
        PendingWorkspaceRows.shared.move(window: old, to: new)
    }

    /// Claims workspace `workspaceID`, which this app is about to create or
    /// just created, for window `windowID`: an open window takes and selects
    /// it; an unregistered id opens a new window with it (at `frame`). The
    /// placement happens when the daemon reports the workspace; a window
    /// never opens before that.
    /// An action run without view-change permission files it into an open
    /// window without showing it, or opens the new window behind.
    /// A claim for the launch window before the restore stays pending even when mirrored (`awaitsRestore`).
    func claimNew(workspaceID: String, window windowID: String, frame: CGRect? = nil) {
        guard services.machines.workspace(id: workspaceID) != nil, !awaitsRestore(windowID) else {
            claims.pending[workspaceID] = windowID
            if let frame, registry.value.window(windowID) == nil { pendingFrames[windowID] = frame }
            if !ActionRunScope.viewChangeAllowed() {
                claims.background.insert(workspaceID)
                let open = registry.value.window(windowID)?.isOpen == true || awaitsRestore(windowID) // the launch window is on screen
                if open { claims.quiet.insert(workspaceID) } else { behindWindows.insert(windowID) }
            }
            return
        }
        // A background create on a Cloud machine nobody opened here waits with its machine (#28609).
        if !ActionRunScope.viewChangeAllowed(), isHeldCloudWorkspace(workspaceID) { return }
        // Already mirrored (the claim came after the delta): place it now.
        claims.pending[workspaceID] = nil
        if let state = states[windowID], registry.value.window(windowID)?.isOpen == true {
            claim(workspaceID: workspaceID, in: state)
        } else {
            openWindow(id: windowID, workspaces: [workspaceID], frame: frame)
        }
    }

    /// A create into a window failed or a close cancelled it: its row goes, and its claim unless it listed (#31502).
    func createFailed(_ id: String, _ error: any Error) -> any Error {
        PendingWorkspaceRows.shared.remove(id)
        services.machines.local.store.personal.forgetExpectedPin(key: id)
        if claims.release(failed: id, listed: services.machines.workspace(id: id) != nil) { repairSelections(previous: membersByWindow) }
        for controller in controllers where controller.state.workspaceID == id { controller.showWorkspace(requested: id) }  // it waited (awaits)
        return error
    }
}

extension AppServices {
    // The creation intent owns this window's keys before the store sees
    // the new workspace. A slow device response never claims focus.
    func showDeviceWorkspace(_ id: String, in preferred: String?, focus: Bool, terminal: Bool, publish: () -> Void) {
        let window = windows.targetWindow(preferring: preferred)
        let controller = windows.controller(for: window)
        let destination = controller?.window
        let previous = controller?.state.workspaceID
        let keyboard = keyRouter.creationInputCoordinator
        let protect = focus && terminal && ActionRunScope.isPersonsAction()
        let intent = protect ? keyboard.beginWorkspace(in: controller, fallbackToCurrentTerminal: false) : nil
        defer {
            let selected = controller?.state.workspaceID == id
            keyboard.resolve(intent, landed: selected, workspace: selected ? id : nil, in: destination)
        }
        windows.claimNew(workspaceID: id, window: window)
        publish()
        windows.reconcileMembership()
        guard focus, ActionRunScope.viewChangeAllowed(), let controller, controller === windows.active,
              controller.state.workspaceID == previous || controller.state.workspaceID == id else { return }
        if controller.content?.workspace.id != id { windows.show(workspaceID: id, in: controller.state, from: .thisWindow) }
        if ActionRunScope.current?.origin == .cli, controller.state.workspaceID == id { windows.bringToFront(controller) }
    }

    func showDeviceTab(_ id: String, in target: String, workspace: String?) {
        guard ActionRunScope.viewChangeAllowed(), let owner = machines.studioDaemon,
              machines.studio(owner) != nil, let model = owner.store.pane(idOrResource: target) else { return }
        if let workspace, windows.active?.state.workspaceID != workspace, let state = windows.active?.state {
            windows.show(workspaceID: workspace, in: state)
        }
        windows.active?.content?.applyLayoutIfChanged()
        guard let pane = paneController(for: model), pane.daemon === owner else { return }
        pane.selectWhenReported(tab: id)
        pane.syncStripFromStore()
        pane.select(StripTabID(id))
        pane.focusContent()
    }
}
