public import CmuxNextDaemon
import Foundation

/// Builds a `WorkspaceBlueprint` into a new workspace with daemon commands:
/// splits (`split`), scrolling columns (`new-pane-right`), extra screens
/// (`new-screen`), terminal tabs in their directories (`new-tab`), browser
/// tabs (`new-frontend-browser-tab`), then the split ratios. Every new
/// terminal gets the workspace's placement environment. Runs off the main
/// actor; one command at a time, since each needs the pane the previous one
/// made, which it reads from `daemon`'s store (`DaemonService.shape(of:after:)`), never the whole tree.
public nonisolated struct WorkspaceBlueprintBuilder: Sendable {
    let daemon: DaemonService
    let connection: DaemonConnection
    let key: WorkspaceKey
    /// Browser tabs need `frontend-browser-tabs-v1`; without it they are left out.
    let browsers: Bool
    /// Engine for a page whose engine was not recorded.
    let defaultEngine: BrowserEngine
    /// Target terminal size derived from the destination window when known.
    public var targetSize: CellSize?
    /// The environment a terminal with a replay file or a classic history
    /// starts with, plus those; its own `env` replaces the daemon's default one.
    public var replayEnvironment: [String: String] = [:]

    public init(daemon: DaemonService, connection: DaemonConnection, key: WorkspaceKey, browsers: Bool,
                defaultEngine: BrowserEngine, targetSize: CellSize? = nil) {
        self.daemon = daemon
        self.connection = connection
        self.key = key
        self.browsers = browsers
        self.defaultEngine = defaultEngine
        self.targetSize = targetSize
    }

    /// Fills workspace `key`, whose first pane holds one new terminal (in
    /// the first tab's directory), with `blueprint`.
    public func build(_ blueprint: WorkspaceBlueprint) async throws {
        guard let firstScreen = blueprint.screens.first else { return }
        guard let workspace = try await daemon.shape(of: key, after: connection),
              let firstPane = workspace.screens.first?.panes.first, let initial = firstPane.surfaces.first else { return }
        try await build(firstScreen, pane: firstPane.handle, initial: initial)
        for screen in blueprint.screens.dropFirst() {
            let created = try await connection.newScreen(in: workspace.handle, size: targetSize)
            try await build(screen, pane: try await pane(holding: created.surface), initial: created.surface)
        }
        try await applyRatios(blueprint)
    }

    private func build(_ screen: WorkspaceBlueprint.Screen, pane: PaneID, initial: SurfaceID) async throws {
        guard let first = screen.columns.first else { return }
        try await fill(first.root, pane: pane, initial: initial)
        var previous = pane
        for column in screen.columns.dropFirst() {
            let created = try await connection.newColumn(rightOf: previous, width: column.width, options: options(for: column.root))
            let next = try await self.pane(holding: created.surface)
            try await fill(column.root, pane: next, initial: created.surface)
            previous = next
        }
    }

    /// `pane` holds one new terminal (`initial`) started for `node`'s first tab.
    private func fill(_ node: WorkspaceBlueprint.Node, pane: PaneID, initial: SurfaceID) async throws {
        switch node {
        case .split(let direction, _, let a, let b):
            let created = try await connection.split(pane, direction: direction, options: options(for: b))
            let other = try await self.pane(holding: created.surface)
            try await fill(a, pane: pane, initial: initial)
            try await fill(b, pane: other, initial: created.surface)
        case .pane(let tabs):
            var closeInitial = false
            for (index, tab) in tabs.enumerated() {
                switch tab {
                case .terminal(let cwd, let replay, let history):
                    // The pane's first terminal is the one it was made with.
                    if index == 0 { continue }
                    try await connection.newTab(in: pane, options: options(cwd: cwd, replay: replay, history: history))
                case .browser(let url, let engine, let profile):
                    guard browsers else { continue }
                    // The copy opens in the page's own browser profile.
                    try await connection.newFrontendBrowserTab(url: url, engine: engine ?? defaultEngine, in: pane, profileID: profile)
                    if index == 0 { closeInitial = true }
                }
            }
            // A pane that starts with a page: its placeholder terminal goes
            // once the page is in, so the pane never empties.
            if closeInitial { try await connection.closeTab(initial) }
        }
    }

    /// New terminal options for a pane whose tabs are `node`'s first leaf.
    private func options(for node: WorkspaceBlueprint.Node) -> SpawnOptions {
        if case .terminal(let cwd, let replay, let history)? = node.tabs.first { return options(cwd: cwd, replay: replay, history: history) }
        return SpawnOptions(size: targetSize, workspace: key)
    }

    private func options(cwd: String?, replay: String?, history: String?) -> SpawnOptions {
        var options = SpawnOptions(cwd: cwd, size: targetSize, workspace: key)
        if replay != nil || history != nil { options.env = Self.replaying(replay, history: history, in: replayEnvironment) }
        return options
    }

    /// `environment` with the replay file a new shell prints once and the
    /// classic panel whose history the new terminal starts with.
    public static func replaying(_ file: String?, history: String? = nil, in environment: [String: String]) -> [String: String] {
        var added: [String: String] = [:]
        if let file { added[Self.replayKey] = file }
        if let history { added[Self.classicHistoryKey] = history }
        return environment.merging(added) { _, new in new }
    }

    public static let replayKey = "CMUX_RESTORE_SCROLLBACK_FILE"
    /// A classic panel id: the daemon copies that panel's own shell history into the new terminal's
    /// (cmux-tui `terminal_history.rs`) and never passes the key to the shell.
    public static let classicHistoryKey = "CMUX_CLASSIC_HISTORY_PANEL"

    private func pane(holding surface: SurfaceID) async throws -> PaneID {
        try await daemon.pane(holding: surface, in: key, after: connection)
    }

    /// Splits are made at the daemon's default ratio; set each to the
    /// blueprint's by walking both trees together (the builder keeps the
    /// original pane as `a` of every split, so the shapes match).
    private func applyRatios(_ blueprint: WorkspaceBlueprint) async throws {
        guard let workspace = try await daemon.shape(of: key, after: connection) else { return }
        for (screen, built) in zip(blueprint.screens, workspace.screens) {
            for (column, layout) in zip(screen.columns, built.layouts) { try await applyRatios(column.root, layout) }
        }
    }

    private func applyRatios(_ node: WorkspaceBlueprint.Node, _ layout: LayoutNode) async throws {
        guard case .split(_, let ratio, let a, let b) = node, case .split(let id, _, _, let current, let builtA, let builtB) = layout else { return }
        if let id, abs(current - ratio) > 0.001 { try await connection.setSplitRatio(id, ratio: ratio) }
        try await applyRatios(a, builtA)
        try await applyRatios(b, builtB)
    }
}
