import CmuxNextPages
import Foundation

extension SettingsModels {
    /// Connection kinds that can toggle `cloudUse` (`setCloud`) with a revision-checked credential instance.
    nonisolated static let cloudToggleableKinds: Set<String> = [
        "api-key", "chatgpt-plan", "claude-token", "grok-plan", "copilot-plan", "kimi-plan",
    ]
}
