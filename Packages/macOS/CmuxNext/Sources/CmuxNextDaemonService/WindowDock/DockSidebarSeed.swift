public import CmuxNextActions
public import CmuxNextDaemon
import CmuxNextCompat
public import CmuxNextWakeups
public import Foundation

/// The Dock sidebar's workspace (cmux#74660): what Toggle Right Dock (Cmd-Opt-B) opens on a window with no right
/// dock. With `dock.json` beside the settings file (``DockConfig``), one pane per control, top to bottom: a terminal
/// running the control's command in its folder, or a browser tab on its URL, at heights weighted like classic's.
/// With no file, one terminal, as before. A file that does not load opens the one terminal too (the caller says so
/// in a toast), so the key always shows the Dock. The App makes the workspace (named Dock, its first terminal
/// started with ``firstTerminal(_:)``) and tracks ``fill(_:workspace:daemon:engine:)``.
public struct DockSidebarSeed {
    public init() {}
    /// What the file asks for: its panes (browser ones only where `browsers`), and whether it is there but broken.
    public struct Plan: Sendable {
        public var panes: [DockConfig.Pane]
        public var broken: Bool
    }

    /// Reads `dock.json` in `configDirectory` on a blocking lane of `work`; the reason a broken file does not load
    /// goes to the log.
    public static func plan(configDirectory: URL, home: String, browsers: Bool, work: BackgroundWork,
                            log: @escaping @MainActor (String) -> Void) async -> Plan {
        let file = DockConfig.file(in: configDirectory)
        let load = (try? await work.run(.userBlocking, mayBlock: .files) { DockConfig.load(file) }) ?? .missing
        switch load {
        case .missing:
            return Plan(panes: [], broken: false)
        case .broken(let reason):
            log(reason)
            return Plan(panes: [], broken: true)
        case .loaded(let config):
            var panes = config.panes(home: home)
            if !browsers { panes.removeAll { if case .browser = $0.kind { true } else { false } } }
            return Plan(panes: panes, broken: false)
        }
    }

    /// How the workspace's first terminal starts when the first pane is a terminal: its folder, the startup line
    /// and its environment (the command rides in ``DockConfig/commandKey``). Nil: a plain terminal.
    public static func firstTerminal(_ panes: [DockConfig.Pane]) -> (directory: String, command: String, env: [String: String])? {
        guard let first = panes.first, case .terminal = first.kind else { return nil }
        return (first.directory, DockConfig.startupCommand, first.env)
    }

    /// The work that fills workspace `id` (its one pane holds the first terminal) with the rest of `panes`, one
    /// daemon command at a time, then sets the heights.
    public static func fill(_ panes: [DockConfig.Pane], workspace id: String, daemon: DaemonService, engine: BrowserEngine) -> ActionWork {
        let key = WorkspaceKey(rawValue: id)
        return ActionWork { @MainActor in
            do {
                try await daemon.perform("dock sidebar layout") { connection in
                    try await build(panes, in: key, daemon: daemon, connection: connection, engine: engine)
                }
                return nil
            } catch {
                return ActionWorkFailure("dock sidebar layout", error)
            }
        }
    }

    static func build(_ panes: [DockConfig.Pane], in key: WorkspaceKey, daemon: DaemonService,
                      connection: DaemonConnection, engine: BrowserEngine) async throws {
        guard !panes.isEmpty, let shape = try await daemon.shape(of: key, after: connection),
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
                if let moved = made.pane { last = moved } else { last = try await daemon.pane(holding: made.surface, in: key, after: connection) }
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
    private static func applyHeights(_ ratios: [Double], in key: WorkspaceKey, daemon: DaemonService,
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
