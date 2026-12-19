import Foundation

struct RestorableAgentHookSessionRecord: Codable, Sendable {
    var sessionId: String
    var workspaceId: String
    var surfaceId: String
    /// Restart-stable panel identity captured from the managed terminal environment.
    var stableSurfaceId: String? = nil
    var cwd: String?
    var transcriptPath: String?
    var pid: Int?
    /// Exact process-generation identity captured when the hook recorded `pid`.
    var pidStartSeconds: Int64?
    var pidStartMicroseconds: Int64?
    var launchCommand: AgentLaunchCommandSnapshot?
    /// Last hook-observed agent permission mode (e.g. Claude's `permission_mode`).
    var lastPermissionMode: String?
    /// Last hook-observed Antigravity model, re-applied as `--model` on restore (#69923).
    var lastModelName: String?
    var isRestorable: Bool?
    var agentLifecycle: AgentHibernationLifecycleState?
    /// Whether the last Stop listed a session cron (CLI `ClaudeHookSessionRecord`).
    var hadSessionCronsAtStop: Bool?
    var updatedAt: TimeInterval
    var activePromptDepth: Int?
    var activePromptTurnIds: [String]?
}
