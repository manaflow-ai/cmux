import CmuxNextSettings
import Foundation

/// Encodes a `revealTurn` push for the legacy script path, queuing onto `window.__cmuxPendingRevealTurn`
/// when `pane.js` has not installed `window.cmuxAcpmuxBridge` yet.
nonisolated enum AgentPaneRevealPayload {
    static func script(turnId: String, tone: Int?, session: String?) -> String {
        let json = JSONValue.string(turnId).compactText
        let pending = (tone.map { ",tone:\($0)" } ?? "") + (session.map { ",session:\(JSONValue.string($0).compactText)" } ?? "")
        return "if(window.cmuxAcpmuxBridge?.revealTurn){window.cmuxAcpmuxBridge?.revealTurn?.(\(json)\(tone.map { ", \($0)" } ?? ""));}else{window.__cmuxPendingRevealTurn={turn:\(json)\(pending)};}"
    }
}

extension AgentPaneView {
    /// Scrolls the transcript to turn `turnId` (a `#turn-<turnId>` link).
    /// A page that has not asked for its handshake yet (a tab the link just
    /// opened) gets the turn with it (``AgentPaneModel/pendingRevealTurn``);
    /// a loaded page gets it through `cmuxAcpmuxBridge.revealTurn`.
    ///
    /// - Parameter turnId: The acpmux turn id from the link.
    public func revealTurn(_ turnId: String) {
        let openedSubagent = AgentPaneShownSubagent(reveal: turnId, session: model.sessionId)
        if let openedSubagent { model.shownSubagent = openedSubagent }
        guard model.hasHandshake else { model.pendingRevealTurn = turnId; return }
        let tone = openedSubagent.flatMap { SubagentTabTitles.shared.tone(of: $0.subagent, of: $0.session) }
        let session = openedSubagent?.session
        deliver([.revealTurn(turnId, tone: tone, session: session)],
                scripts: [AgentPaneRevealPayload.script(turnId: turnId, tone: tone, session: session)])
    }
}
