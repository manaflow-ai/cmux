import AppKit

extension MacScreenPaneView {
    /// Whether the screen takes input: open, with no card, a current frame and
    /// a connected, unstalled session. Card visibility is not enough because
    /// automatic reconnect keeps the last frame visible without a card.
    static func takesInput(gate: MacScreenPaneModel.Gate, card: MacScreenCard?, viewOnly: Bool = false,
                           hasFrame: Bool, sessionConnected: Bool,
                           stalled: Bool = false, reconnecting: Bool = false) -> Bool {
        gate == .open && card == nil && hasFrame && sessionConnected && !stalled && !reconnecting && !viewOnly
    }
}
