import CmuxNextActions
import CmuxNextCompat
import CmuxNextDaemon
import Foundation

/// Moves across sessions (plans/cmux-next/data-model.md 1.5): they move
/// references, never processes. A terminal tab of session S moved into a
/// workspace homed on H becomes a remote-terminal tab on H; a remote
/// reference moved into a workspace homed on its terminal's session becomes
/// a plain terminal tab again (`terminal.project`).
extension RemoteTerminalService {
    /// The pane a moved or opened tab lands in: the workspace's first
    /// screen's default pane, else its first pane.
    static func landingPane(in workspace: WorkspaceModel) -> PaneModel? {
        guard let screen = workspace.screens.first else { return nil }
        return screen.defaultPane.flatMap(screen.pane) ?? screen.panes.first
    }

    /// True when `tab` cannot reopen on `destination` (another session) without losing its chat or meeting the
    /// daemon's refusal (cmux-tui `conversation_tab.machine_mismatch`):
    /// - a reference to another computer's detached conversation (`remote` of kind conversation): reopening it there
    ///   would start an empty chat and drop the reference; moving the conversation itself is later work;
    /// - an agent tab whose record names a machine's own store (`registry:<id>`, cmux-tui `store_host`) that is not
    ///   `destination`, or that already has a session: only that machine's `agent-session-start` binds a session there.
    @MainActor static func chatStaysOnItsMachine(_ tab: TabModel, destination: DaemonService) -> Bool {
        if tab.remote?.kind == .conversation { return true }
        guard let record = tab.agentSession, record.host.hasPrefix(MachineRegistry.registryHostPrefix) else { return false }
        let named = record.host.dropFirst(MachineRegistry.registryHostPrefix.count).lowercased()
        return record.session != nil || (destination.store.registryID ?? destination.identity?.sessionID)?.lowercased() != named
    }

    /// Moves `tab` from `source` into `workspace` on `destination` (another
    /// session). `completion` gets whether it moved.
    func move(_ tab: TabModel, from source: DaemonService, to workspace: WorkspaceModel, on destination: DaemonService,
              completion: @escaping (Bool) -> Void) {
        let registry = services.registry
        guard let target = Self.landingPane(in: workspace) else {
            // An empty workspace (no pane yet) cannot hold the tab.
            registry.refuse(RefusalStrings.noPaneID(workspace.displayName))
            return completion(false)
        }
        guard let sourceConnection = source.connection, let destinationConnection = destination.connection else {
            registry.refuse(WorkspaceVerbStrings.machineNotConnected)
            return completion(false)
        }
        // A browser, chat or page tab has no process to reference there: it reopens there on the same page.
        guard tab.kind == .pty || tab.kind == .remoteTerminal else {
            // A chat of a machine's own store never leaves that machine (cmux-tui `conversation_tab.machine_mismatch`;
            // remote-spaces-DESIGN.md rules 1 and 2, D8): refused here with the person's message, not the daemon's error.
            if Self.chatStaysOnItsMachine(tab, destination: destination) {
                registry.refuse(RemoteStrings.moveTabAcrossMachines)
                return completion(false)
            }
            return reopen(tab, in: target, closingOn: sourceConnection, on: destinationConnection, completion: completion)
        }
        let targetHandle = target.handle
        let surface = tab.surface
        let title = tab.displayTitle.isEmpty ? nil : tab.displayTitle
        if tab.kind == .remoteTerminal, let ref = tab.remote, destination.identity?.sessionID == ref.sessionID {
            // Home again: a plain terminal tab on its own session.
            guard let path = resourcePath(of: target, in: workspace) else { return completion(false) }
            let known = resource(for: ref, on: destination)
            let index = target.tabs.count
            let (name, pinned) = (tab.name, tab.pinned)
            registry.track(Task { [weak self] in
                do {
                    var resource = known
                    if resource == nil { resource = try await destinationConnection.keepTerminal(ref.terminalID) }
                    guard let resource else {
                        completion(false)
                        return ActionWorkFailure(RemoteStrings.machineHasNoTerminal)
                    }
                    let projected = try await destinationConnection.projectTerminal(resource, into: path, index: index, name: name)
                    // Its pin comes home too (best effort, like the name on the way out).
                    if pinned { try? await destinationConnection.state.setTabPinned(projected.id, true) }
                    _ = try? await destinationConnection.setTerminalKeep(.terminal(ref.terminalID), keep: false)
                    try await sourceConnection.closeTab(surface)
                    self?.forget(tabID: tab.id)
                    completion(true)
                    return nil
                } catch {
                    completion(false)
                    return ActionWorkFailure("move terminal home", error)
                }
            })
            return
        }
        guard destination.supports(DaemonCapability.remoteTerminalTabs.rawValue) else {
            registry.refuse(RemoteStrings.needsRemoteTerminalTabs)
            return completion(false)
        }
        // The terminal's session and id: a remote reference keeps pointing
        // at the same terminal; a plain tab's terminal runs on `source`.
        let ref: RemoteTerminalRef
        let resource: ResourceID?
        if tab.kind == .remoteTerminal, let existing = tab.remote {
            ref = existing
            resource = nil
        } else if let terminal = tab.terminalID, let session = source.identity?.sessionID {
            ref = RemoteTerminalRef(sessionID: session, terminalID: terminal, sessionName: sessionName(of: source))
            resource = tab.terminalResourceID
        } else {
            return completion(false)
        }
        let terminalConnection = tab.kind == .remoteTerminal ? services.machines.daemon(session: ref.sessionID)?.connection : sourceConnection
        land(tab, closingOn: sourceConnection, on: destinationConnection, completion: completion) { [weak self] in
            // Kept first: closing the old tab must never end it. A failed keep fails the move; the tab stays.
            let kept = try await terminalConnection?.keepTerminalIfReaping(ref.terminalID)
            if let known = kept ?? resource { self?.remember(ref, resource: known) }
            return try await destinationConnection.newRemoteTerminalTab(ref, in: targetHandle, title: title).surface
        }
    }

    /// A new terminal on `machine` shown as a remote-terminal tab in
    /// `pane` (whose workspace is homed on `home`). The terminal has no tab
    /// on `machine`: `create-terminal {detached}` (`detached-terminals-v1`),
    /// else created in one of the machine's workspaces (a scratch one when
    /// it has none) and that tab closed. With `direction` the tab lands in a
    /// new split of `pane` (right or bottom, or `edge` when given) instead of a tab of it.
    ///
    /// `name` is the tab's own name (what `open-remote` finds it by the next time), `command` is typed
    /// into the new shell, `ratio` is the split's share for the new pane and `keepFocus` leaves the
    /// user's focus where it was (daemons without `tab-split-keep-focus-v1` take focus anyway). `typing` is typed
    /// as is, with no newline added (a New Tab page's `!command`).
    func openTerminal(on machine: DaemonService, in pane: PaneModel, home: DaemonService, cwd: String?,
                      splitting direction: SplitDirection? = nil, name tabName: String? = nil, command: String? = nil,
                      ratio: Double? = nil, keepFocus: Bool = false, typing: String? = nil, edge: PaneEdge? = nil, placed: (@MainActor (SurfaceID) -> Void)? = nil,
                      finished: (@MainActor (SurfaceID?) -> Void)? = nil) -> ActionWorkFailure? {
        // Only the tab's session stores the reference; the terminal's session
        // needs no new capability.
        guard home.supports(DaemonCapability.remoteTerminalTabs.rawValue) else {
            return ActionWorkFailure(RemoteStrings.needsRemoteTerminalTabs)
        }
        guard let machineConnection = machine.connection, let homeConnection = home.connection,
              let session = machine.identity?.sessionID else { return ActionWorkFailure(notConnected(machine.connection == nil ? machine : home)) }
        let name = sessionName(of: machine)
        let paneHandle = pane.handle
        let detached = machine.supports(DaemonCapability.detachedTerminals.rawValue)
        let existing = machine.store.workspaces.first { $0.key != nil }?.key
        let controller = services.paneController(for: pane)
        let targetSize: CellSize? = if let direction {
            controller.flatMap { paneProjectedSplitTerminalSize($0, axis: direction == .right ? .horizontal : .vertical, ratio: ratio ?? 0.5) }
                ?? servicesSinglePaneTerminalSize(services)
        } else {
            controller?.newTerminalSize ?? servicesSinglePaneTerminalSize(services)
        }
        services.registry.track(Task { [weak self] in
            var createdSurface: SurfaceID?; defer { finished?(createdSurface) }
            do {
                let terminal: TerminalID
                let resource: ResourceID?
                if detached {
                    let created = try await machineConnection.createDetachedTerminal(cwd: cwd, size: targetSize)
                    (terminal, resource) = (created.terminalID, created.terminalResourceID)
                } else {
                    var key = existing
                    var scratch: WorkspaceKey?
                    if key == nil {
                        let created = try await machineConnection.createWorkspace(name: name)
                        (key, scratch) = (created.key, created.key)
                    }
                    guard let key else { return ActionWorkFailure("open terminal on machine: no workspace") }
                    (terminal, resource) = try await machineConnection.createUnplacedTerminal(in: key, cwd: cwd, size: targetSize)
                    if let scratch { _ = try? await machineConnection.closeWorkspace(scratch) }
                }
                let ref = RemoteTerminalRef(sessionID: session, terminalID: terminal, sessionName: name)
                if let resource { self?.remember(ref, resource: resource) }
                let created = try await homeConnection.newRemoteTerminalTab(ref, in: paneHandle, title: RemoteStrings.terminalOn(name))
                if let tabName { try await homeConnection.renameTab(created.surface, to: tabName) }
                // Placed by moving the new tab to a split of its pane (move-tab-to-split): no local seed shell.
                if let direction {
                    _ = try await homeConnection.moveTabToSplit(created.surface, pane: paneHandle, edge: edge ?? (direction == .right ? .right : .bottom),
                                                                ratio: ratio, keepFocus: keepFocus)
                }
                createdSurface = created.surface; placed?(created.surface)
                // The terminal exists and is placed; a command that cannot be typed is reported, not rolled back.
                if let text = command.map({ $0 + "\n" }) ?? typing, !text.isEmpty {
                    guard let resource else { return ActionWorkFailure(RemoteStrings.machineHasNoTerminal) }
                    try await machineConnection.writeTerminal(resource, text: text)
                }
                return nil
            } catch {
                return ActionWorkFailure("open terminal on machine", error)
            }
        })
        return nil
    }

    /// The name stored on a reference (the placeholder label while the
    /// session is away).
    func sessionName(of daemon: DaemonService) -> String {
        if daemon.isLocal { return daemon.identity?.machineName ?? MacName().hostName() }
        return services.machines.machineName(daemon.machineID) ?? daemon.identity?.machineName ?? daemon.identity?.session ?? daemon.machineID
    }

    private func resourcePath(of pane: PaneModel, in workspace: WorkspaceModel) -> PaneResourcePath? {
        guard let screen = workspace.screens.first(where: { $0.panes.contains { $0 === pane } }),
              let workspaceID = workspace.resourceID, let screenID = screen.resourceID, let paneID = pane.resourceID else { return nil }
        return PaneResourcePath(workspace: workspaceID, screen: screenID, pane: paneID)
    }
}
