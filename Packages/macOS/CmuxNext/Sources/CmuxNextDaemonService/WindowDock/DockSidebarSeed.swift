public import CmuxNextActions
public import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextWakeups
public import Foundation

/// The Dock sidebar's workspace (cmux#74660): what Toggle Right Dock (Cmd-Opt-B) opens on a window with no right
/// dock. Priority order:
/// 1. NEXT's `dock.json` beside the settings file (`~/.config/cmux-next/dock.json`)
/// 2. Classic cmux's `dock.json` (`~/.config/cmux/dock.json`)
/// 3. Nothing: the empty Dock page, with New Chat (the composer) and New Terminal (Austin 2026-12-10: "the screen
/// default is nothing there and u can click ... to get a tab"). A broken `dock.json` opens it too (the caller says so
/// in a toast), so Cmd-Opt-B always opens the Dock.
///
/// Classic's saved session Dock is not a seed (cmux#83826): Classic import already brings each classic window's Dock
/// into that window's right dock, once (`makeClassicDock`). Reading classic's live session file again on every
/// Cmd-Opt-B copied whatever tab classic's Dock last held (a stray example.org page) into every new dock, in place of
/// the empty Dock page.
public struct DockSidebarSeed {
    public init() {}

    /// What seeds the new right dock: `dock.json` controls (panes), or empty (the empty Dock page, ``opensEmptyPage``).
    public nonisolated struct Plan: Sendable, Equatable {
        public var panes: [DockConfig.Pane]
        public var broken: Bool

        public init(panes: [DockConfig.Pane] = [], broken: Bool = false) {
            self.panes = panes
            self.broken = broken
        }

        /// Whether the dock opens empty, on the empty Dock page: no `dock.json` pane seeds it.
        public var opensEmptyPage: Bool { panes.isEmpty }

        /// Whether background daemon work is needed after creating the workspace's first terminal.
        public var needsFill: Bool {
            panes.count > 1 || panes.first.map { if case .browser = $0.kind { true } else { false } } == true
        }
    }

    /// Reads NEXT's `dock.json`, else classic's `dock.json`, using `paths` (``BuildStatePaths``).
    public static func plan(
        paths: BuildStatePaths = .current,
        home: String = NSHomeDirectory(),
        browsers: Bool,
        work: BackgroundWork,
        log: @escaping @MainActor (String) -> Void
    ) async -> Plan {
        await plan(
            configDirectory: paths.configDirectory,
            classicConfigURL: paths.classicDockConfigFile(),
            home: home,
            browsers: browsers,
            work: work,
            log: log
        )
    }

    /// Reads NEXT's `dock.json`, else classic's `dock.json`, on a blocking lane of `work`; the reason a broken
    /// `dock.json` does not load goes to `log`.
    public static func plan(
        configDirectory: URL,
        classicConfigURL: URL? = nil,
        home: String,
        browsers: Bool,
        work: BackgroundWork,
        log: @escaping @MainActor (String) -> Void
    ) async -> Plan {
        let load = (try? await work.run(.userBlocking, mayBlock: .files) {
            DockConfig.loadWithClassicFallback(configDirectory: configDirectory, classicURL: classicConfigURL)
        }) ?? .missing
        switch load {
        case .missing:
            return Plan()
        case .broken(let reason):
            log(reason)
            return Plan(broken: true)
        case .loaded(let config):
            var panes = config.panes(home: home)
            if !browsers { panes.removeAll { if case .browser = $0.kind { true } else { false } } }
            return Plan(panes: panes)
        }
    }

    /// How the workspace's first terminal starts when the first pane is a terminal: its folder, optional startup
    /// command and environment. Nil: a plain terminal in the caller's default directory.
    public static func firstTerminal(_ plan: Plan) -> (directory: String, command: String?, env: [String: String])? {
        firstTerminal(plan.panes).map { ($0.directory, $0.command, $0.env) }
    }

    /// How the workspace's first terminal starts when the first pane of `dock.json` is a terminal: its folder,
    /// the startup line and its environment (the command rides in ``DockConfig/commandKey``). Nil: a plain terminal.
    public static func firstTerminal(_ panes: [DockConfig.Pane]) -> (directory: String, command: String, env: [String: String])? {
        guard let first = panes.first, case .terminal = first.kind else { return nil }
        return (first.directory, DockConfig.startupCommand, first.env)
    }

    /// The work that fills workspace `id` (its one pane holds the first terminal) from `plan`, one daemon command
    /// at a time, then sets the split ratios.
    public static func fill(_ plan: Plan, workspace id: String, daemon: DaemonService, engine: BrowserEngine) -> ActionWork {
        let key = WorkspaceKey(rawValue: id)
        return ActionWork { @MainActor in
            do {
                try await daemon.perform("dock sidebar layout") { connection in
                    try await build(plan.panes, in: key, daemon: daemon, connection: connection, engine: engine)
                }
                return nil
            } catch {
                return ActionWorkFailure("dock sidebar layout", error)
            }
        }
    }

    nonisolated static func build(_ panes: [DockConfig.Pane], in key: WorkspaceKey, daemon: DaemonService,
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
