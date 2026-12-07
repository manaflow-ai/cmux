import Foundation

extension AgentPaneHandOff {
    /// Spends the Send's gesture now: its reserved ticket (this connection's, fresh, for exactly this
    /// start), else the person's gesture within ``AgentPaneUserGestures/lifetime``, else the credit of
    /// the folder pick that spent the click (a too-big card's repository, #40957). True when one paid.
    /// Taken once per start and never given back, so no later frame can replay it.
    func takeGesture(_ method: String, ticket: String?, params: [String: Any]?) -> Bool {
        let transport = model.transport
        if let ticket, let params {
            // The pane's latest connection, even while its socket is down: needing an open socket refused the start (cmux#73990).
            return transport.gestures.redeem(ticket, connection: transport.connection ?? transport.current, method: method, params: params)
        }
        return transport.gestures.consume()
            || transport.pickCredit.take(connection: transport.current, now: transport.gestures.uptime, lifetime: AgentPaneUserGestures.lifetime) == true
    }
}
