import CmuxNextDaemon

/// What the theme observation reads, and the optimistic themes (`pending`) it settles.
extension ThemeCoordinator {
    /// The theme fields the coordinator's one observation reads (`start()`). A workspace's own themes come in as
    /// `PersonalStore.workspaceThemesRevision`, which moves only when one of them changed: the personal list is sent
    /// whole on every personal change (a reorder, a pin, a group change, a notification's move to the top), and a read
    /// of every row's theme woke this observation, and its apply over every window, for each of them.
    static func themeInputs(_ store: DaemonStore, terminalThemes: TerminalThemeStore, workspaceBackgrounds: WorkspaceBackgroundStore,
                            workspaceOpacities: WorkspaceBackgroundStore, appearanceScopes: WorkspaceBackgroundStore) -> [String?] {
        store.profiles.map(\.theme)
            + [String(store.personal.workspaceThemesRevision), String(describing: store.personal.terminalThemes),
               String(describing: terminalThemes.themes), String(describing: workspaceBackgrounds.backgrounds),
               String(describing: workspaceOpacities.backgrounds), String(describing: appearanceScopes.backgrounds),
               String(store.identity?.supports(DaemonCapability.personalTerminals.rawValue) ?? false)]
    }

    /// The pending value until the daemon reports it, then the saved one. A read only: it runs inside tracked reads
    /// (a strip tab item's theme badge), so the pending value is dropped by ``settlePending()``, never here.
    func settled(_ target: ThemePreview.Target, saved: String?) -> String? {
        guard let value = pending[target] else { return saved }
        return value
    }

    /// Drops each pending theme the daemon now reports. Runs where a theme is set (`commit`) and when a theme field
    /// changed (the observation's body), outside any tracked read; costs the pending themes (a few, in flight).
    func settlePending() {
        for (target, value) in pending where value == savedTheme(of: target) { pending[target] = nil }
    }

    /// The theme `target` has saved (personal state, or the app-local file for an older home daemon's terminals).
    func savedTheme(of target: ThemePreview.Target) -> String? {
        switch target {
        case .room(let room): services.machines.local.store.profile(room)?.theme
        case .workspace(let id): savedWorkspaceTheme(id)
        case .terminal(let key): savedTerminalTheme(key)
        }
    }

    /// Workspace `workspaceID`'s own theme in personal state; reads that workspace's choices only.
    func savedWorkspaceTheme(_ workspaceID: String) -> String? {
        WindowProfiles.qualified(workspaceID, machines: services.machines).flatMap {
            services.machines.local.store.personal.choices(session: $0.session, key: $0.key)?.theme
        }
    }
}
