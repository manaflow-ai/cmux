import CmuxMobileDesign
import Foundation

/// A subagent transcript's footer: what the subagent is doing or how it ended, or, while it runs
/// and its Mac can't be reached, that the Mac is offline (nothing more can come, so no spinner).
struct SubagentFooter: Equatable, Sendable {
    var state: AgentSubagent.State
    /// Its latest tool call's title (shown while it runs).
    var action: String?
    var offline: Bool

    /// The glyph's state: disconnected while offline.
    var glyph: AgentSubagent.State { offline && state == .running ? .disconnected : state }

    var text: String {
        if offline, state == .running {
            return String(localized: "mobile.agentChat.subagent.macOffline", defaultValue: "Mac offline", bundle: .module)
        }
        return state == .running ? (action ?? "Working") : state.label
    }

    init(_ agent: AgentSubagent, offline: Bool) {
        state = agent.state
        action = agent.action
        self.offline = offline
    }

    /// The footer as the transcript draws it: "Mac offline" waits out the chat's
    /// ``QuietStatusGate`` (the shared 10 s connectionQuiet bound), so a blip on a phone
    /// network keeps the subagent's own line, as the chat's status line does.
    @MainActor
    init(_ agent: AgentSubagent, offline: Bool, quietStatus: QuietStatusGate) {
        // Read the main-actor gate here, not inside `&&`'s nonisolated autoclosure.
        let shown = quietStatus.isShown
        self.init(agent, offline: offline && shown)
    }
}
