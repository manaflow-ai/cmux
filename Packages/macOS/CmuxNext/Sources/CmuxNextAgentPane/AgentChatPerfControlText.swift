import Foundation

/// Localized refusals for `agent.chat.perf` (`agentPane.chatPerf.*`), kept in `CmuxNextAgentPane` so
/// `Bundle.localizedModule` reads this module's `Localizable.xcstrings`.
package nonisolated struct AgentChatPerfControlText {
    package nonisolated init() {}
    package static var seconds: String { String(localized: "agentPane.chatPerf.seconds", defaultValue: "seconds must be a whole number from 1 to %lld", bundle: .localizedModule) }
    package static var needsTab: String { String(localized: "agentPane.chatPerf.needsTab", defaultValue: "Name the chat tab to measure.", bundle: .localizedModule) }
    package static var noTab: String { String(localized: "agentPane.chatPerf.noTab", defaultValue: "That tab is no longer open.", bundle: .localizedModule) }
    package static var notAgentChat: String { String(localized: "agentPane.chatPerf.notAgentChat", defaultValue: "That tab isn't an agent chat.", bundle: .localizedModule) }
    package static var pageNotLoaded: String {
        String(localized: "agentPane.chatPerf.pageNotLoaded", defaultValue: "That chat's page isn't loaded. Open the chat once, then measure it again.", bundle: .localizedModule)
    }
    package static var pageAsleep: String {
        String(
            localized: "agentPane.chatPerf.pageAsleep",
            defaultValue: "That chat's page is asleep while it's hidden, and measuring doesn't wake it. Show the chat, then measure it again.",
            bundle: .localizedModule)
    }
    package static var noCapture: String {
        // retry-prompt-ok: a developer's perf capture command; they re-run it
        String(localized: "agentPane.chatPerf.noCapture", defaultValue: "That chat's page can't measure itself. Update cmux, then try again.", bundle: .localizedModule)
    }
    package static var running: String {
        // retry-prompt-ok: a developer's perf capture command; they re-run it
        String(localized: "agentPane.chatPerf.running", defaultValue: "That chat is already being measured. Try again when that capture ends.", bundle: .localizedModule)
    }
}
