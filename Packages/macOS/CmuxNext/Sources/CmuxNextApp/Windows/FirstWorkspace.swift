import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeEngine
import CmuxNextSettings

/// Wait for the daemon to distinguish Home from the person's own workspaces.
/// A fresh profile opens one workspace in its saved work style. Classic
/// migration can replace a first-run placeholder with its saved selection.
@MainActor
struct FirstWorkspaceLaunch {
    let manager: WindowManager

    /// Match Cmd-N. Composer uses the New Tab page. A Classic handoff
    /// defaults to Terminals until the missing preference is seeded.
    var opensComposer: Bool {
        let services = manager.services
        if let template = services.settings?.snapshot.newTabTemplate { return template != .terminal }
        return !services.environment.classicUpgrade
    }

    /// The new workspace's id, or nil when the tree has one of the user's own. Nothing is decided
    /// or made while the rule waits for Home: before `ensure_home` answers, the tree cannot tell
    /// Home from a workspace of the person's own (a fresh store's snapshot can show Home before
    /// its kind row). Then a listed Home counts though `ensure_home` named none (`homeListed`).
    func create(leftover: [String]) async -> String? {
        let home = manager.services.home, store = manager.services.daemon.store, local = manager.services.machines.local
        let needsWorkspace = manager.startsInWorkspace
        let opens = await FirstWorkspaceLanding().opens({
            home.ensure.freshFacts(emptyTree: store.workspaces.needsFirstWorkspace(leftover: leftover, home: home.homeWorkspaceID),
                                   classicHome: home.dock.isClassic || needsWorkspace, homeEnsured: home.homeWorkspaceID != nil,
                                   homeListed: home.homeWorkspace != nil, canEnsure: local.supports(DaemonCapability.workspaceKind.rawValue))
        }, listed: { home.homeWorkspace?.id })
        switch opens {
        case let .home(id)?: return id
        case .newTab?:
            guard let id = await manager.createWorkspace(newTabPage: opensComposer) else { return nil }
            return await FirstWorkspaceLanding().made(id) { store.workspaces.contains { $0.id == id } }
        case nil: return nil
        }
    }

    /// Used for the provisional snapshot and again once the live registry is ready.
    /// Prefer the saved selection. Never borrow from closed or private windows.
    func setupWorkspace(in state: WindowState) -> String? {
        let services = manager.services
        func usable(_ id: String) -> Bool {
            guard let workspace = services.workspace(id: id) else { return false }
            return !workspace.isAnyHome && !workspace.ephemeral
                && (services.home.homeWorkspaceID == nil || workspace.resourceID != services.home.homeWorkspaceID)
        }
        if let id = state.workspaceID, usable(id) { return id }
        let members = manager.registry.members(of: state.id)
        if let id = state.profileWorkspaces[state.profileID], members.contains(id), usable(id) { return id }
        return members.first(where: usable)
    }

    /// A saved Chief view can be the only content of the front window.
    /// Use a workspace in the next open window before creating anything else.
    func landOnWorkspace() {
        let registry = manager.registry.value
        let front = manager.active?.state.id
        for window in [front].compactMap({ $0 }) + registry.recency.filter({ $0 != front }) {
            guard window != manager.services.onboarding.immersiveDedicatedWindowID, registry.window(window)?.isOpen == true, !registry.isIncognito(window) else { continue }
            let state = manager.state(for: window)
            guard let id = setupWorkspace(in: state), let target = manager.liveController(for: window) else { continue }
            if state.workspaceID != id || state.page != nil { manager.select(id, in: state) }
            target.showWorkspace(requested: id)
            if manager.active !== target { manager.bringToFront(target) }
            return
        }
    }

    /// Shows `workspaceID` (the one `create` decided on, before the restore placed what was asked for meanwhile)
    /// in its window, unless a workspace of the person's own came since (dogfood gate v2.2.3, `type`).
    func land(_ workspaceID: String?, leftover: [String] = []) {
        let services = manager.services
        guard let workspaceID, services.machines.workspace(id: workspaceID) != nil,
              services.daemon.store.workspaces.needsFirstWorkspace(leftover: leftover + [workspaceID], home: services.home.homeWorkspaceID)
        else { return }
        _ = manager.reveal(workspaceID: workspaceID)
    }
}
