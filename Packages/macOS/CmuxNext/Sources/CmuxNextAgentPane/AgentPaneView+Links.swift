import Foundation

extension AgentPaneView {
    /// Scrolls the transcript to turn `turnId` (a `#turn-<turnId>` link).
    /// A page that has not asked for its handshake yet (a tab the link just
    /// opened) gets the turn with it (``AgentPaneModel/pendingRevealTurn``);
    /// a loaded page gets it through `cmuxAcpmuxBridge.revealTurn`. Either
    /// way the page waits a few seconds for the row, then gives up quietly.
    /// The id reaches the page as a JSON string, never as script text.
    ///
    /// - Parameter turnId: The acpmux turn id from the link.
    public func revealTurn(_ turnId: String) {
        let openedSubagent = AgentPaneShownSubagent(reveal: turnId, session: model.sessionId)
        if let openedSubagent { model.shownSubagent = openedSubagent }
        guard model.hasHandshake else {
            model.pendingRevealTurn = turnId
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: turnId, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return }
        let tone = openedSubagent.flatMap { SubagentTabTitles.shared.tone(of: $0.subagent, of: $0.session) }
        let session = openedSubagent?.session
        let toneArg = tone.map { ", \($0)" } ?? ""
        let pendingTone = tone.map { ",tone:\($0)" } ?? ""
        let pendingSession: String
        if let session,
           let sessionData = try? JSONSerialization.data(withJSONObject: session, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
           let sessionJSON = String(data: sessionData, encoding: .utf8) {
            pendingSession = ",session:\(sessionJSON)"
        } else {
            pendingSession = ""
        }
        let script = "if(window.cmuxAcpmuxBridge?.revealTurn){window.cmuxAcpmuxBridge?.revealTurn?.(\(json)\(toneArg));}else{window.__cmuxPendingRevealTurn={turn:\(json)\(pendingTone)\(pendingSession)};}"
        deliver([.revealTurn(turnId, tone: tone, session: session)], scripts: [script])
    }
}
