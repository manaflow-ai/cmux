import CmuxNextSettings
import Foundation

/// Builds the JS snippet that delivers a turn reveal when the page has no host-event stream yet.
nonisolated enum AgentPaneRevealPayload {
    /// Pass the full 3-arg `(turnId, tone, session)` form when a session is known so `revealTurn`
    /// never falls back to an empty session on prewarmed spares.
    static func script(turnId: String, tone: Int?, session: String?) -> String {
        let json = JSONValue.string(turnId).compactText
        let pending = (tone.map { ",tone:\($0)" } ?? "") + (session.map { ",session:\(JSONValue.string($0).compactText)" } ?? "")
        let callArgs = session.map { "\(json), \(tone.map(String.init) ?? "undefined"), \(JSONValue.string($0).compactText)" }
            ?? "\(json)\(tone.map { ", \($0)" } ?? "")"
        return "if(window.cmuxAcpmuxBridge?.revealTurn){window.cmuxAcpmuxBridge?.revealTurn?.(\(callArgs));}else{window.__cmuxPendingRevealTurn={turn:\(json)\(pending)};}"
    }

    /// Thaws a frozen page, publishes `.revealTurn`, and preserves both reconnect-handshake and
    /// direct-script delivery if the host-event buffer overflows under load.
    @MainActor
    static func deliver(_ turnId: String, tone: Int?, session: String?, to view: AgentPaneView) {
        view.model.transport.beforePageWork?()
        let script = script(turnId: turnId, tone: tone, session: session)
        guard let pageEvents = view.pageEvents else { view.evaluateScript(script); return }
        if pageEvents.publish(.revealTurn(turnId, tone: tone, session: session)) { return }
        view.model.pendingRevealTurn = turnId
        view.evaluateScript(script)
        if let connection = view.model.transport.connection { view.model.transport.close(connection: connection) }
    }
}

extension AgentPaneView {
    /// Scroll the chat view to `turnId` once its bridge is ready.
    public func revealTurn(_ turnId: String) {
        let openedSubagent = AgentPaneShownSubagent(reveal: turnId, session: model.sessionId)
        if let openedSubagent { model.shownSubagent = openedSubagent }
        guard model.hasHandshake else { model.pendingRevealTurn = turnId; return }
        let tone = openedSubagent.flatMap { SubagentTabTitles.shared.tone(of: $0.subagent, of: $0.session) }
        AgentPaneRevealPayload.deliver(turnId, tone: tone, session: openedSubagent?.session, to: self)
    }
}
