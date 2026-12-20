public import CmuxNextActions
public import CmuxNextDaemon

@MainActor package enum RemoteTerminalCreation {
    /// Snapshot both links before returning any work. During SSH redial the
    /// surviving socket can queue creates that steal focus after recovery.
    /// The terminal runs on this daemon and only its reference belongs to home.
    package static func start(on machine: DaemonService, in paneHandle: PaneID, home: DaemonService, name: String,
                                    cwd: String?, size targetSize: CellSize?, direction: SplitDirection?,
                                    tabName: String?, title: String, command: String?, typing: String?,
                                    ratio: Double?, keepFocus: Bool, missingTerminal: String,
                                    remember: @escaping @MainActor (RemoteTerminalRef, ResourceID) -> Void,
                                    placed: (@MainActor (SurfaceID) -> Void)?,
                                    finished: (@MainActor (SurfaceID?) -> Void)?) -> ActionWork? {
        guard let machineConnection = machine.creationConnection, let homeConnection = home.creationConnection,
              let session = machine.identity?.sessionID else { return nil }
        let detached = machine.supports(DaemonCapability.detachedTerminals.rawValue)
        let existing = machine.store.workspaces.first { $0.key != nil }?.key
        // task-owner: returned to the action registry, which awaits terminal placement and typing.
        return Task {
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
                if let resource { remember(ref, resource) }
                let created = try await homeConnection.newRemoteTerminalTab(ref, in: paneHandle, title: title)
                if let tabName { try await homeConnection.renameTab(created.surface, to: tabName) }
                // Placed by moving the new tab to a split of its pane (move-tab-to-split): no local seed shell.
                if let direction {
                    _ = try await homeConnection.moveTabToSplit(created.surface, pane: paneHandle, edge: direction == .right ? .right : .bottom,
                                                                ratio: ratio, keepFocus: keepFocus)
                }
                createdSurface = created.surface; placed?(created.surface)
                // The terminal exists and is placed; a command that cannot be typed is reported, not rolled back.
                if let text = command.map({ $0 + "\n" }) ?? typing, !text.isEmpty {
                    guard let resource else { return ActionWorkFailure(missingTerminal) }
                    try await machineConnection.writeTerminal(resource, text: text)
                }
                return nil
            } catch {
                return ActionWorkFailure("open terminal on machine", error)
            }
        }
    }
}
