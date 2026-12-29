/// What happens to a command that still runs in a workspace that frees its terminals.
public nonisolated enum WorkspaceFreeingRunningCommandsSetting: String, CaseIterable, Sendable, Equatable, Hashable, Codable {
    /// The terminal and its workspace's shells keep running.
    case never
    /// The command ends; opening the tab types it again without running it.
    case relaunch
}

/// `workspaces.hibernation.*` in cmux.json (plans/cmux-next/workspace-hibernation-DESIGN.md): whether
/// idle workspaces leave memory on their own, and after how long. Absent keys take their defaults
/// (on, 60 minutes); a bad value takes its default (a number out of range, the nearest bound) plus a
/// diagnostic.
public nonisolated struct WorkspaceHibernationSettings: Sendable, Equatable {
    /// Default values matching `schemas/settings/source/workspace-hibernation.json`.
    public static let defaultValues = WorkspaceHibernationSettings()

    /// Whether idle workspaces hibernate on their own.
    public var enabled: Bool
    /// Minutes a workspace stays idle before it hibernates (memory pressure shortens it).
    public var idleMinutes: Double
    /// Minutes a workspace of a space no window shows stays idle before it hibernates.
    public var hiddenSpaceMinutes: Double
    /// `workspaces.freeing.enabled`: whether a hibernated workspace's idle shells end (on by default).
    public var freeingEnabled: Bool
    /// `workspaces.freeing.idleMinutes`: minutes of no use before a hibernated workspace's idle shells end.
    public var freeingIdleMinutes: Double
    /// `workspaces.freeing.agents`: whether an idle Claude Code or Codex TUI with a recorded session frees too (on).
    public var freeingAgents: Bool
    /// `workspaces.freeing.runningCommands`: whether a running command keeps its terminal (`never`, the default) or
    /// ends and is typed again on show (`relaunch`).
    public var freeingRunningCommands: WorkspaceFreeingRunningCommandsSetting

    public init(enabled: Bool = true, idleMinutes: Double = 60,
                hiddenSpaceMinutes: Double = 15,
                freeingEnabled: Bool = true, freeingIdleMinutes: Double = 1440,
                freeingAgents: Bool = true,
                freeingRunningCommands: WorkspaceFreeingRunningCommandsSetting = .never) {
        self.enabled = enabled
        self.idleMinutes = idleMinutes
        self.hiddenSpaceMinutes = hiddenSpaceMinutes
        self.freeingEnabled = freeingEnabled
        self.freeingIdleMinutes = freeingIdleMinutes
        self.freeingAgents = freeingAgents
        self.freeingRunningCommands = freeingRunningCommands
    }
}
