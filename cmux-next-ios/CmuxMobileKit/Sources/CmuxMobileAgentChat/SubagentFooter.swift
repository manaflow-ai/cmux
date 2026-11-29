import CmuxMobileDesign
import Foundation

/// A subagent transcript's footer: what the subagent is doing or how it ended, or, while it runs
/// and its Mac has been unreachable for the chat's quiet bound (``QuietStatusGate``), that the Mac is
/// offline (nothing more can come, so no spinner). A blip under the bound shows the running state.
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

    /// `quiet` is the chat's gate (``AgentChatStore/quietStatus``), which counts an offline Mac as
    /// down: the footer says offline only once that has lasted ``QuietStatusGate/threshold``.
    init(_ agent: AgentSubagent, offline: Bool, quiet: QuietStatusGate) {
        state = agent.state
        action = agent.action
        self.offline = offline && quiet.isShown
    }
}
