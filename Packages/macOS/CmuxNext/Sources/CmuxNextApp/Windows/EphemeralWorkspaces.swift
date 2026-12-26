import AppKit
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextLayout

// Incognito workspaces on a daemon with state resources are `ephemeral`
// (state-ownership.md 2): created with `workspace.create {ephemeral: true}`,
// recognized by the flag the daemon publishes, closed by the daemon at its
// next start and never recorded in closed history. The flag replaces the
// app's crash ledger (`IncognitoWorkspaceLedger`) for them: a workspace
// that comes back flagged after a crash, while the daemon kept running, is
// the daemon's to close (OWNERSHIP-PRINCIPLES.md); the app shows it in an
// incognito window, never a normal one, and never closes it.
@MainActor
enum EphemeralWorkspaces {
    /// True when `workspaceID` is flagged ephemeral by its daemon.
    static func isEphemeral(_ workspaceID: String, _ manager: WindowManager) -> Bool {
        manager.services.machines.workspace(id: workspaceID)?.0.ephemeral == true
    }

    /// The workspaces `daemon` flags ephemeral. Membership observes them (`observeMembership`): a flag can land
    /// after reconcile placed its workspace in a normal window, and the ledger drops it then (#31039).
    static func ephemeralIDs(_ daemon: DaemonService) -> Set<String> {
        Set(daemon.store.workspaces.lazy.filter(\.ephemeral).map(\.id))
    }

    /// Another machine's private workspaces: that machine's app shows and closes them, so no window here lists one.
    static func othersPrivateIDs(_ daemon: DaemonService) -> Set<String> { daemon.isLocal ? [] : ephemeralIDs(daemon) }

    static func listed(_ ids: [String], of daemon: DaemonService) -> [String] {
        let hidden = othersPrivateIDs(daemon)
        return hidden.isEmpty ? ids : ids.filter { !hidden.contains($0) }
    }

    /// The workspace `id` of this Mac: only this Mac's private ones are closed with their window.
    static func own(_ id: String, _ machines: MachineRegistry) -> (WorkspaceModel, DaemonService)? {
        machines.workspace(id: id).flatMap { $0.1.isLocal ? $0 : nil }
    }

    /// The local daemon has said whether it serves state resources.
    static func localDaemonServes(_ manager: WindowManager) -> Bool { manager.services.daemon.store.servesStateResources }

    /// New incognito window on a daemon with state resources: an ephemeral
    /// workspace whose terminal tab is replaced by one incognito browser
    /// tab on `address`. The window waits in `pendingEphemeralWindows` for
    /// the workspace (reconcile gives it the first ephemeral orphan).
    static func newIncognitoWorkspace(_ manager: WindowManager, window windowID: String, address: String, choice: BrowserEngineChoice,
                                      space: ProfileID? = nil) {
        let daemon = manager.services.daemon
        let browserTabs = manager.services.cache.browserTabs
        manager.pendingEphemeralWindows.append(windowID)
        Task { @MainActor in
            defer {
                manager.pendingEphemeralWindows.removeAll { $0 == windowID }
                // Workspaces held back while this one was created get placed.
                manager.reconcileMembership()
                manager.endIncognitoSessionIfUnused()
            }
            guard let connection = daemon.connection else { return }
            do {
                guard let (workspace, tab) = try await daemon.createdWorkspace(on: connection, ephemeral: true, focus: true, placed: {
                    manager.reconcileMembership(); return manager.registry.members(of: windowID) }) else { return } // past its bound: this window's
                if let space, let key = workspace.key { try await manager.pinToIncognitoSpace(key, space, on: daemon) }
                manager.claimNew(workspaceID: workspace.id, window: windowID)
                manager.recordIncognitoWorkspaces() // the ledger has it now, not at the next membership sync
                guard let pane = daemon.store.pane(containing: tab.surface) else { return }
                _ = try await browserTabs.open(choice, in: pane.handle, on: daemon, url: address, incognito: true)
                try await connection.closeTab(tab.surface)
            } catch is WorkspaceCreateUnanswered {
                manager.services.registry.refuse(RefusalStrings.incognitoUnanswered)
            } catch {
                daemon.logger.error("new incognito window failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Placements for ephemeral workspaces no window lists and no claim
    /// names: the incognito window waiting for one, else a new incognito
    /// window (a workspace another client made ephemeral).
    static func placements(_ manager: WindowManager, live: [String], placements: [String: String]) -> [String: String] {
        guard manager.agentIncognito.creating.isEmpty else { return [:] } // an agent session's create claims its own first
        let registered = manager.registry.value
        var result: [String: String] = [:]
        var waiting = manager.pendingEphemeralWindows.filter { registered.window($0) == nil }
        for id in live where registered.owner(of: id) == nil && placements[id] == nil && !registered.discarding.contains(id) {
            guard isEphemeral(id, manager) else { continue }
            let window = waiting.isEmpty ? UUID().uuidString.lowercased() : waiting.removeFirst()
            manager.registry.apply { registry in
                registry.markIncognito(window)
                return WindowRegistry.Changes()
            }
            _ = manager.incognitoProfile()
            result[id] = window
        }
        // A workspace another client made ephemeral: the ledger updates as soon as the app knows the flag.
        if !result.isEmpty { manager.recordIncognitoWorkspaces() }
        return result
    }

    /// Waits until the local daemon's ephemeral flags are known (its state
    /// snapshot arrived, or it serves no state resources), so a workspace a
    /// crashed run left ephemeral goes to an incognito window, never a
    /// normal one. The daemon, not the app, closes it.
    static func awaitFlags(_ manager: WindowManager) async {
        guard manager.services.daemon.connection?.mirrorsSessionState == true else { return }
        await manager.services.daemon.store.sessionStateResolved()
    }
}
