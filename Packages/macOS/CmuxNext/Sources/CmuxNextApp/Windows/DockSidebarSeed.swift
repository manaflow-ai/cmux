import CmuxNextAppCore
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation

/// The Dock sidebar's workspace (cmux#74660): what Toggle Right Dock (Cmd-Opt-B) opens on a window with no right
/// dock. With `dock.json` beside the settings file (``DockConfig``), one pane per control, top to bottom: a terminal
/// running the control's command in its folder, or a browser tab on its URL, at heights weighted like classic's.
/// With no file, one terminal, as before. A file that does not load says so in a toast and opens the one terminal,
/// so the key always shows the Dock. The workspace is named Dock either way.
@MainActor
struct DockSidebarSeed {
    let services: AppServices
    let windowID: String

    /// Makes the workspace in this window; its id once the daemon made it (the panes follow in tracked work), nil
    /// on failure.
    func create(cwd: String?) async -> String? {
        let file = DockConfig.file(in: BuildStatePaths.current.configDirectory)
        let load = await Task.detached { DockConfig.load(file) }.value
        let home = NSHomeDirectory()
        var panes: [DockConfig.Pane] = []
        switch load {
        case .missing:
            break
        case .loaded(let config):
            panes = config.panes(home: home)
        case .broken(let reason):
            services.daemon.logger.error("dock.json: \(reason, privacy: .public)")
            services.registry.refuse(RefusalStrings.dockConfigBroken)
        }
        let daemon = services.daemon
        let browsers = daemon.supports(DaemonCapability.frontendBrowserTabs.rawValue)
        if !browsers { panes.removeAll { if case .browser = $0.kind { true } else { false } } }
        var spawn = WorkspaceSpawn(cwd: cwd, name: RefusalStrings.dockWorkspaceName)
        if case .terminal? = panes.first?.kind, let first = panes.first {
            spawn.cwd = first.directory
            spawn.command = DockConfig.startupCommand
            spawn.env = first.env
        }
        let id: String
        do {
            id = try await services.windows.createWorkspace(spawn, on: daemon, into: windowID)
        } catch {
            daemon.logger.error("create dock workspace failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        guard !panes.isEmpty else { return id }
        let engine: BrowserEngine = if case .open(let choice) = services.cache.browserTabs.resolve(requested: nil) { choice.engine } else { .webkit }
        let key = WorkspaceKey(rawValue: id)
        // task-owner: the Dock's other panes, one daemon command at a time; the workspace already shows.
        services.registry.track(ActionWork { @MainActor in
            do {
                try await daemon.perform("dock sidebar layout") { connection in
                    try await Self.build(panes, in: key, daemon: daemon, connection: connection, engine: engine)
                }
                return nil
            } catch {
                return ActionWorkFailure("dock sidebar layout", error)
            }
        })
        return id
    }

    /// Fills workspace `key` (its one pane holds the first terminal, already running the first control when it is
    /// one) with `panes`: each next one split off under the last, then the heights.
    nonisolated static func build(_ panes: [DockConfig.Pane], in key: WorkspaceKey, daemon: DaemonService,
                                  connection: DaemonConnection, engine: BrowserEngine) async throws {
        guard let shape = try await daemon.shape(of: key, after: connection),
              let first = shape.screens.first?.panes.first, let initial = first.surfaces.first else { return }
        var last = first.handle
        if case .browser(let url) = panes[0].kind {
            try await connection.newFrontendBrowserTab(url: url, engine: engine, in: last)
            try await connection.closeTab(initial)
        }
        for pane in panes.dropFirst() {
            switch pane.kind {
            case .terminal:
                let made = try await connection.newCommandPane(below: last, in: key, command: DockConfig.startupCommand,
                                                               cwd: pane.directory, env: pane.env)
                if let pane = made.pane { last = pane } else { last = try await daemon.pane(holding: made.surface, in: key, after: connection) }
            case .browser(let url):
                // The page's pane starts with a terminal (a split always does), which goes once the page is in.
                let made = try await connection.split(last, direction: .down, options: SpawnOptions(cwd: pane.directory, workspace: key))
                last = try await daemon.pane(holding: made.surface, in: key, after: connection)
                try await connection.newFrontendBrowserTab(url: url, engine: engine, in: last)
                try await connection.closeTab(made.surface)
            }
        }
        try await applyHeights(DockConfig.ratios(panes.map(\.weight)), in: key, daemon: daemon, connection: connection)
    }

    /// Each split of the column, top down (every one keeps the pane above as its first half), takes its ratio.
    private nonisolated static func applyHeights(_ ratios: [Double], in key: WorkspaceKey, daemon: DaemonService,
                                                 connection: DaemonConnection) async throws {
        guard !ratios.isEmpty, let screen = try await daemon.shape(of: key, after: connection)?.screens.first,
              var node = screen.layouts.first else { return }
        for ratio in ratios {
            guard case .split(let id, _, _, let current, _, let below) = node else { return }
            if let id, abs(current - ratio) > 0.001 { try await connection.setSplitRatio(id, ratio: ratio) }
            node = below
        }
    }
}
