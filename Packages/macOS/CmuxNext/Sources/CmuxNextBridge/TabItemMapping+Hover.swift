import CmuxNextDaemon
import CmuxNextTabs
import Foundation

/// A tab's hover card facts (`TabHoverFacts`, Leo 2026-10-14): what kind of tab it is, what
/// it is doing and since when, from the records the strip already reads. An agent chat's
/// come from its acpmux session (`lane`, model, folder); a terminal's from its agent
/// detector, how long its command has run or, at its prompt, when it last printed, with its branch.
extension TabItemMapping {
    func hoverFacts(_ tab: TabModel, turns: AgentTurnStateStore) -> (facts: TabHoverFacts, folder: String?) {
        var facts = TabHoverFacts()
        switch tab.kind {
        case .browser:
            facts.kind = .browser
        case .conversation:
            guard let ref = tab.agentSession else { return (facts, nil) }
            facts.kind = .agentChat
            let detail = turns.detail(for: ref)
            let cloudV2 = CloudChatTabMark.isCloudV2(harness: ref.harness)
            // A Cloud v2 chat's model rides with the bridge's agent prefix; the card names the model alone.
            facts.model = cloudV2 ? detail?.model.map(CloudChatTabMark.cloudV2ModelID) : detail?.model
            facts.activity = switch detail?.laneState {
            case "working"?: .working
            case "input"?: .needsInput
            case "idle"?: .idle
            case "failed"?, "lost"?: .failed
            default: nil
            }
            facts.since = detail?.laneSinceMs.map(SidebarMapping.date(ms:))
            // What the chat is on: the turn's prompt while one runs (never acpmux's inbox notice), else its last message.
            let prompt = detail.flatMap { $0.promptIsNotice || $0.turnStartedAtMs == nil ? nil : $0.prompt }
            facts.latest = [prompt, turns.lastMessage(for: ref)].lazy.compactMap { $0 }
                .first { !$0.allSatisfy(\.isWhitespace) }
            // Who the chat was before its rename; a tab the person named reads as their name only.
            if tab.name?.isEmpty ?? true { facts.formerName = turns.formerName(for: ref) }
            // A Cloud v2 chat runs on its machine: this Mac's folder is not where it works, so the card and subtitle name none.
            return (facts, cloudV2 ? nil : detail?.cwd.map(SidebarMapping.shared.abbreviate))
        case .pty:
            facts.kind = .terminal
            facts.branch = tab.gitBranch.flatMap { $0.isEmpty || tab.gitDetached ? nil : $0 }
            if let agent = tab.agent {
                facts.activity = switch agent.state {
                case .working: .working
                case .blocked: .needsInput
                case .idle, .done: .idle
                case .unknown: nil
                }
                facts.since = agent.sinceMs.map(SidebarMapping.date(ms:))
            } else if let since = SidebarMapping.commandStart(tab) {
                facts.activity = .running
                facts.since = SidebarMapping.date(ms: since)
            } else if let prompt = tab.promptSinceMs {
                // Counted from when this client saw it when the daemon's clock runs ahead, as `commandStart`
                // does; with no output since the daemon started or adopted the terminal, from its prompt.
                func clamped(_ ms: UInt64, seen: Date?) -> UInt64 {
                    seen.map { min(ms, UInt64($0.timeIntervalSince1970 * 1000)) } ?? ms
                }
                let at = tab.lastOutputMs.map { clamped($0, seen: tab.lastOutputSeenAt) }
                    ?? clamped(prompt, seen: tab.promptSeenAt)
                facts.lastOutput = SidebarMapping.date(ms: at)
            }
        case .remoteTerminal, .other:
            break
        }
        return (facts, nil)
    }
}
