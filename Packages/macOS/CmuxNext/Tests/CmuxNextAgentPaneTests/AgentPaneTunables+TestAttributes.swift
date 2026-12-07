@testable import CmuxNextAgentPane
import CmuxNextDesign

/// The page attributes for explicit tunables, through Rust's `agent_pane_document` like the app.
extension AgentPaneTunables {
    static func attributes(topStripStyle: AgentPaneTopStripStyle,
                           thoughtHeader: AgentPaneThoughtHeader = .duration,
                           thoughtFoldThreshold: AgentPaneThoughtFoldThreshold = .every,
                           needsYou: AgentPaneNeedsYouStyle = .pinned, needsYouPill: Bool = true,
                           iconFamily: IconFamily = .pack) -> [String: String] {
        document(topStripStyle: topStripStyle, thoughtHeader: thoughtHeader,
                 thoughtFoldThreshold: thoughtFoldThreshold, needsYou: needsYou,
                 needsYouPill: needsYouPill, iconFamily: iconFamily).attributes
    }
}
