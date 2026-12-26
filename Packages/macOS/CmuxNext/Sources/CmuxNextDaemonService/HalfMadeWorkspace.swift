import CmuxNextDaemon
import CmuxNextWakeups

/// A workspace a failed or cut-off import left half made on `daemon`. The person may already work in it.
@MainActor
public struct HalfMadeWorkspace {
    private let id: String
    private let daemon: DaemonService
    /// The daemon process that made it, by ``recorded``; nil when nobody recorded one.
    private var maker: String?

    public init(_ id: String, on daemon: DaemonService) {
        self.id = id
        self.daemon = daemon
    }

    /// The workspace a former launch kept as ``recorded``.
    public init(recorded: String, on daemon: DaemonService) {
        let parts = recorded.split(separator: "@", maxSplits: 1).map(String.init)
        self.init(parts.first ?? recorded, on: daemon)
        maker = parts.count > 1 ? parts[1] : nil
    }

    /// Its id and the daemon process that has it now, for a later launch's ``closeUntouched(windows:)``.
    public var recorded: String { daemon.identity.map { "\(id)@\($0.pid)" } ?? id }

    /// Closes it with its terminals, unless a command or an agent runs in one of them or someone typed in one (an older
    /// daemon does not say).
    ///
    /// The store may not show yet what was started a moment ago, or while the connection was down, so it first catches
    /// up with the daemon. When it cannot within five seconds the workspace stays open: a spare workspace is better
    /// than a lost command, and the import makes the workspace again beside it.
    public func closeUnlessUsed() async {
        guard let (workspace, key, connection) = await idle() else { return }
        for terminal in workspace.screens.flatMap(\.panes).flatMap(\.tabs).filter({ $0.kind == .pty }).compactMap(\.terminalResourceID) {
            if (try? await TerminalInputFact(terminal, on: connection).typed()) == true { return }
        }
        guard !workspace.runsCommandOrAgent else { return } // read again after those replies
        _ = try? await connection.closeWorkspace(key, endTerminals: true)
    }

    /// Closes the workspace this launch started with once an import took its place; Home stays.
    public func closeUnlessHome() async {
        guard let workspace = daemon.store.workspace(id: id), workspace.kind != "home", let key = workspace.key else { return }
        _ = try? await daemon.connection?.closeWorkspace(key, endTerminals: true, ifEmpty: false)
    }

    /// Closes the empty workspace a former launch started with, only when the person left it as it was: one terminal nobody
    /// typed in, nothing running, and no name, color, icon, pin, description or task of theirs. What cannot be read
    /// counts as used, and so does a terminal another daemon process started: only that one knew what was typed.
    /// It also stays when it is all its window holds (`windows`: the workspaces of each).
    /// - Returns: Why it stayed; nil when it closed.
    @discardableResult
    public func closeUntouched(windows: [[String]]) async -> String? {
        let kept = await keptReason(windows: windows)
        if let kept { daemon.logger.info("starting workspace kept: \(kept, privacy: .public)") }
        return kept
    }

    private func keptReason(windows: [[String]]) async -> String? {
        guard windows.contains(where: { $0.contains(id) && $0.count > 1 }) else { return "alone in its window, or in none" }
        guard let (workspace, key, connection) = await idle() else { return "in use, gone, or the store is behind" }
        guard let maker, maker == daemon.identity.map({ String($0.pid) }) else { return "another daemon process made it" }
        guard let terminal = onlyTerminal(of: workspace) else { return "not one terminal" }
        guard let typed = try? await TerminalInputFact(terminal, on: connection).typed() else { return "the daemon does not say whether anyone typed" }
        guard !typed else { return "typed in" }
        // Read after that reply, right before the close: a name, a tab or a command that came meanwhile keeps it.
        guard (workspace.kind ?? "normal") == "normal", workspace.nameSource == .auto, workspace.color == nil, workspace.icon == nil,
              !workspace.pinned, !workspace.keepAwake, workspace.workspaceDescription == nil, workspace.taskStatus == nil,
              workspace.checklist.isEmpty else { return "named or marked" }
        guard onlyTerminal(of: workspace) == terminal, !workspace.runsCommandOrAgent else { return "used meanwhile" }
        do { _ = try await connection.closeWorkspace(key, endTerminals: true) } catch { return "close failed: \(error)" }
        return nil
    }

    private func onlyTerminal(of workspace: WorkspaceModel) -> ResourceID? {
        let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
        return tabs.count == 1 && tabs[0].kind == .pty ? tabs[0].terminalResourceID : nil
    }

    /// The workspace by the daemon's state now; nil when something runs in it, it is gone, or the store cannot catch up.
    private func idle() async -> (WorkspaceModel, WorkspaceKey, DaemonConnection)? {
        let caughtUp = FirstOutcome<Bool>()
        let daemon = daemon
        let catchUp = Task { caughtUp.resolve((try? await daemon.appliedThroughSyncBarrier()) != nil) }
        let bound = DemandTimer(owner: "HalfMadeWorkspace.catchUp")
        bound.schedule(after: .seconds(5)) { caughtUp.resolve(false) }
        let current = await caughtUp.value()
        bound.cancel()
        catchUp.cancel()
        guard current, daemon.store.session.hasCurrentSnapshot, let connection = daemon.connection,
              let workspace = daemon.store.workspace(id: id), let key = workspace.key, !workspace.runsCommandOrAgent else { return nil }
        return (workspace, key, connection)
    }
}
