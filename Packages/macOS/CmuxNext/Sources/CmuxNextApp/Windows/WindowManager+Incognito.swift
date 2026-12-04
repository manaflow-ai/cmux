import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextLayout

// Incognito windows (user decision 2026-09-30): a whole window whose
// browser pages use one off-the-record browser profile (Chromium in-memory
// context, WebKit non-persistent store). Terminals in it are normal
// terminals. Nothing moves between an incognito window and a normal one
// (`WindowRegistry`), closing one closes its workspaces, the last one
// closing deletes the browser data, and none is restored after relaunch.
extension WindowManager {
    /// Opens a new incognito window whose workspace holds one browser tab on
    /// `url` (a blank page when nil). Returns the window id at once; the
    /// window opens when the daemon reports the workspace.
    /// `space`: an incognito space (spaces-overhaul-DESIGN.md rule 2): the window shows it, its workspace is
    /// pinned to it, and the space is deleted once the window is gone (`endIncognitoSpacesIfUnused`).
    @discardableResult
    func newIncognitoWindow(url: URL? = nil, space: ProfileID? = nil) -> String {
        let windowID = UUID().uuidString.lowercased()
        registry.apply { registry in
            registry.markIncognito(windowID)
            return WindowRegistry.Changes()
        }
        if let space {
            incognitoSpaces[windowID] = space
            state(for: windowID).enterProfile(space)
            recordIncognitoWorkspaces() // a crash from here on still deletes the space at the next launch
        }
        // The session begins now, so the window's first page is incognito.
        _ = incognitoProfile()
        let daemon = services.daemon
        let browserTabs = services.cache.browserTabs
        let choice: BrowserEngineChoice = if case .open(let choice) = browserTabs.resolve(requested: nil, url: url) {
            choice
        } else {
            BrowserEngineChoice(engine: .webkit)
        }
        let address = url?.absoluteString ?? "about:blank"
        if EphemeralWorkspaces.localDaemonServes(self) {
            EphemeralWorkspaces.newIncognitoWorkspace(self, window: windowID, address: address, choice: choice, space: space)
            return windowID
        }
        // Claimed before anything else runs: the pending claim keeps the session alive until the window opens.
        let key = WorkspaceKey.generate()
        claimNew(workspaceID: key.rawValue, window: windowID)
        recordIncognitoWorkspaces() // the ledger has it before the daemon creates it
        Task { [services] in
            guard let connection = daemon.connection else {
                claims.pending[key.rawValue] = nil
                return endIncognitoSessionIfUnused()
            }
            do {
                _ = try await WorkspaceCreation.create(key, name: nil, on: connection, repair: services.emptyWorkspaces, terminalFirst: false) { created in
                    if let space { try await pinToIncognitoSpace(key, space, on: daemon) }
                    let terminal = try await WorkspaceCreation.firstTerminal(in: created, cwd: NewTerminalStart.defaultFolder(on: daemon) ?? NSHomeDirectory(), on: connection)
                    if let pane = terminal.pane {
                        _ = try await browserTabs.open(choice, in: pane, on: daemon, url: address, incognito: true)
                        if let surface = terminal.surface { try await connection.closeTab(surface) }
                    }
                    return created.rawValue
                }
            } catch {
                daemon.logger.error("new incognito window failed: \(String(describing: error), privacy: .public)")
                claims.pending[key.rawValue] = nil
                endIncognitoSessionIfUnused()
            }
        }
        return windowID
    }

    /// The incognito session's browser profile, begun on first use.
    func incognitoProfile() -> BrowserProfileID {
        if let profile = incognitoSession { return profile }
        let profile = services.browserStores.offTheRecord.begin()
        incognitoSession = profile
        return profile
    }

    /// True when `workspaceID` belongs to an incognito window: listed by
    /// one, claimed for one that is about to open, or discarded with a
    /// closed one (its pages must still never use a normal store).
    func isIncognito(workspace workspaceID: String) -> Bool {
        let value = registry.value
        if value.discarding.contains(workspaceID) || EphemeralWorkspaces.isEphemeral(workspaceID, self) { return true }
        if let owner = value.owner(of: workspaceID) { return value.isIncognito(owner) }
        return claims.pending[workspaceID].map(value.isIncognito) ?? false
    }

    /// `isIncognito(workspace:)` from this workspace's own facts (no workspace list or whole registry read, F6; `value` only for a pending claim).
    func isIncognito(workspace w: WorkspaceModel) -> Bool {
        w.ephemeral || (registry.incognitoByWorkspace[w.id] ?? claims.pending[w.id].map { registry.value.isIncognito($0) } ?? false)
    }

    /// True when window `windowID` is incognito.
    func isIncognito(window windowID: String) -> Bool {
        registry.value.isIncognito(windowID)
    }
    /// The windows stage 0's launch images keep: open, not incognito (`WindowLaunchImages`).
    var launchImageWindows: [(id: String, window: NSWindow)] { controllers.compactMap { c in c.window.flatMap { isIncognito(window: c.state.id) ? nil : (c.state.id, $0) } } }

    /// The browser profile a page of `workspaceID` uses: the incognito
    /// session's for an incognito window, else nil (the caller's default).
    func browserProfile(forWorkspace workspaceID: String?) -> BrowserProfileID? {
        if let own = workspaceID.flatMap(agentIncognito.profile(forWorkspace:)) { return own } // an agent session's own
        guard let workspaceID, isIncognito(workspace: workspaceID) else { return nil }
        return incognitoProfile()
    }

    /// Closes the workspaces of closed incognito windows on their daemons
    /// (terminals end with them), then ends the incognito session when no
    /// incognito window is left.
    func discard(_ workspaceIDs: [String]) {
        for id in workspaceIDs {
            guard let (workspace, daemon) = services.machines.workspace(id: id), let key = workspace.key else { continue }
            let terminals = WorkspaceClose.closing(workspace, on: daemon)
            daemon.send("close-workspace") { try await WorkspaceClose.close(key, terminals: terminals, on: $0) }
        }
        endIncognitoSessionIfUnused()
    }

    /// Ends the incognito session (every engine drops its data) once no
    /// incognito window is registered or about to open.
    /// Writes the incognito ledger (workspace ids only).
    func recordIncognitoWorkspaces() {
        let value = registry.value
        var ids = value.discarding
        for window in value.windows where value.isIncognito(window.id) { ids.formUnion(window.workspaceIDs) }
        for (workspace, window) in claims.pending where value.isIncognito(window) { ids.insert(workspace) }
        // The daemon closes ephemeral workspaces itself; the ledger keeps only incognito workspaces it does not know as such.
        incognitoLedger.record(ids.filter { !EphemeralWorkspaces.isEphemeral($0, self) }, spaces: Set(incognitoSpaces.values.map(\.rawValue)))
    }

    /// Pins the incognito window's workspace `key` on `daemon` to its incognito space, so the window, which shows
    /// that space, lists it.
    func pinToIncognitoSpace(_ key: WorkspaceKey, _ space: ProfileID, on daemon: DaemonService) async throws {
        guard let session = daemon.store.registryID, let home = services.machines.local.connection else { return }
        try await home.pinWorkspace(session: session, key: key, to: space)
    }

    /// Deletes each incognito space whose window is gone (closed, or never opened): its workspaces close with
    /// the space, as Delete Space closes the workspaces only that space shows. Nothing of it is kept.
    func endIncognitoSpacesIfUnused() {
        let value = registry.value
        let open = Set(value.windows.filter { $0.isOpen }.map(\.id)).union(claims.pending.values).union(pendingEphemeralWindows)
        for (window, space) in incognitoSpaces where !open.contains(window) {
            incognitoSpaces[window] = nil
            services.machines.local.send("delete-profile") { _ = try await $0.deleteProfile(space, moveTo: nil) }
        }
    }

    func endIncognitoSessionIfUnused() {
        endIncognitoSpacesIfUnused()
        guard let profile = incognitoSession else { return }
        let value = registry.value
        let open = value.windows.contains { value.isIncognito($0.id) && !agentIncognito.isSessionWindow($0.id) }
        let pending = claims.pending.values.contains(where: value.isIncognito) || !pendingEphemeralWindows.isEmpty
        guard !open, !pending else { return }
        incognitoSession = nil
        incognitoHistoryReset?()
        services.browserStores.offTheRecord.end(profile)
    }

    /// Quit: incognito windows are never restored, so their workspaces
    /// close now (on the daemons), before the window state is saved.
    func closeIncognitoWindowsForTermination() async {
        // Incognito spaces go with their windows: none is restored.
        if let home = services.machines.local.connection {
            for space in Set(incognitoSpaces.values) { _ = try? await home.deleteProfile(space, moveTo: nil) }
        }
        incognitoSpaces = [:]
        let value = registry.value
        let ids = value.windows.filter { value.isIncognito($0.id) }.flatMap(\.workspaceIDs)
        guard !ids.isEmpty else { return }
        for id in ids {
            guard let (workspace, daemon) = services.machines.workspace(id: id), let key = workspace.key,
                  let connection = daemon.connection else { continue }
            let terminals = WorkspaceClose.closing(workspace, on: daemon)
            try? await WorkspaceClose.close(key, terminals: terminals, on: connection)
        }
    }

    /// Records which incognito window each of its tabs is in, so a tab
    /// moved into a new workspace returns to that window (reconcile).
    func rememberIncognitoTabs() {
        let value = registry.value
        var homes: [String: String] = [:]
        for window in value.windows where value.isIncognito(window.id) {
            for id in window.workspaceIDs {
                for tab in services.workspace(id: id)?.screens.flatMap(\.panes).flatMap(\.tabs) ?? [] { homes[tab.id] = window.id }
            }
        }
        incognitoTabHomes = homes
    }

    /// Where content moved out of a workspace came from: its window and
    /// kind, captured before the move (the source may close with it).
    struct MoveOrigin {
        var window: String?
        var incognito: Bool
    }

    func moveOrigin(of workspaceID: String?) -> MoveOrigin {
        guard let workspaceID else { return MoveOrigin(window: nil, incognito: false) }
        return MoveOrigin(window: windowID(ofWorkspace: workspaceID), incognito: isIncognito(workspace: workspaceID))
    }

    /// Shows workspace `key`, just made from content moved out of `origin`,
    /// in a window of the origin's kind: `preferred` (usually the active
    /// window) when it matches, else the origin's window. `newWindow` opens
    /// a new window of that kind beside the origin's (`openMovedWindow`;
    /// incognito even before the daemon reports the workspace); an open one
    /// places it by `workspaces.newPlacement`.
    func placeMoved(_ key: String, from origin: MoveOrigin, preferred: WindowState?, newWindow: Bool, select shows: Bool = true) {
        if newWindow {
            openMovedWindow([key], from: origin, select: shows)
            return
        }
        let target = preferred.flatMap { isIncognito(window: $0.id) == origin.incognito ? $0 : nil }
            ?? origin.window.flatMap { registry.value.window($0)?.isOpen == true ? states[$0] : nil }
        guard let target else { return }
        let rule = NewWorkspacePlacements.rule(for: target.id, in: self)
        claim(workspaceID: key, in: target, select: shows)
        NewWorkspacePlacements.expect(key, in: target.id, byDefault: rule, windows: self)
    }

    /// The window a workspace is shown in, for move checks.
    func windowID(ofWorkspace workspaceID: String) -> String? {
        registry.value.owner(of: workspaceID) ?? claims.pending[workspaceID]
    }

    /// True when moving content of workspace `source` into workspace
    /// `target` would cross between an incognito window and a normal one.
    func crossesIncognito(from source: String?, to target: String?) -> Bool {
        if let crossed = agentIncognito.crossing(from: source, to: target) { return crossed } // never in or out of an agent's own
        guard let source, let target else { return false }
        return isIncognito(workspace: source) != isIncognito(workspace: target)
    }

    /// True when moving content of workspace `source` into (a new workspace
    /// of) window `windowID` would cross kinds.
    func crossesIncognito(from source: String?, toWindow windowID: String) -> Bool {
        guard let source else { return agentIncognito.session(ofWindow: windowID) != nil }
        return agentIncognito.crosses([source], toWindow: windowID) || isIncognito(workspace: source) != isIncognito(window: windowID)
    }
}

// An agent session's own incognito workspace (`AgentIncognitoSessions`): made without focus, in a window kept behind.
extension WindowManager {
    /// The first pane of session `id`'s workspace, made in the background on first use (again after it closed).
    func agentIncognitoPane(session id: String) async throws(AutomationTabError) -> PaneModel {
        if let pane = agentSessionPane(id) { return pane }
        if let pending = agentIncognito.pendingCreates[id] { await pending.value } else {
            let daemon = services.daemon
            // The daemon closes ephemeral workspaces itself after a crash: only one with state resources.
            guard EphemeralWorkspaces.localDaemonServes(self), let connection = daemon.connection else { throw .unavailable }
            let window = agentIncognito.newWindow(for: id)
            registry.apply { $0.markIncognito(window); return WindowRegistry.Changes() }
            behindWindows.insert(window)
            agentIncognito.beginCreating(id)
            let task = Task { [weak self] in
                guard let self else { return }
                defer { agentIncognito.endCreating(id); agentIncognito.pendingCreates[id] = nil; reconcileMembership() }
                do {
                    guard let (workspace, _) = try await daemon.createdWorkspace(on: connection, ephemeral: true, focus: false, placed: { [] })
                    else { return }
                    // The session ended meanwhile: its workspace goes at once.
                    guard agentIncognito.window(of: id) == window else { return await closeAgentWorkspace(workspace.id) }
                    agentIncognito.attach(workspace: workspace.id, to: id)
                    // Without view-change permission the window opens behind, never key, and selects nothing else.
                    ActionRunScope.carrying(ActionRunScope(origin: .script, allowsViewChange: false)) { claimNew(workspaceID: workspace.id, window: window) }
                    recordIncognitoWorkspaces()
                } catch {
                    daemon.logger.error("agent incognito workspace failed: \(String(describing: error), privacy: .public)")
                }
            }
            agentIncognito.pendingCreates[id] = task
            await task.value
        }
        guard let pane = agentSessionPane(id) else { throw .unavailable }
        return pane
    }

    private func agentSessionPane(_ id: String) -> PaneModel? {
        agentIncognito.workspace(of: id).flatMap { services.daemon.store.workspace(id: $0) }?.screens.flatMap(\.panes).first
    }

    /// Closes a session's workspace (its terminals end with it); returns once the daemon answered.
    func closeAgentWorkspace(_ id: String) async {
        guard let (workspace, daemon) = services.machines.workspace(id: id), let key = workspace.key, let connection = daemon.connection else { return }
        do { try await WorkspaceClose.close(key, terminals: WorkspaceClose.closing(workspace, on: daemon), on: connection) } catch {
            daemon.logger.error("agent incognito workspace close failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// `WindowRegistry.crossesIncognito`, and into or out of an agent session's own window.
    func crossesKinds(_ ids: [String], to windowID: String) -> Bool {
        registry.value.crossesIncognito(ids, to: windowID) || agentIncognito.crosses(ids, toWindow: windowID)
    }
}
