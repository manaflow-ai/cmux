import Foundation

/// The user's agent pane customization (``AgentPaneCustomization``: `theme.css`, `layout.json`,
/// `registry.js`) pushed to the page.
extension AgentPaneView {
    /// Pushes ``customization`` to the page, even an empty one (it clears
    /// what removed files left behind).
    func applyCustomization() {
        deliver(AgentPageEvent.customization(customization), scripts: customization.scripts())
    }

    /// Re-pushes a non-empty ``customization`` to a page that may not have
    /// had its bridge yet (a load finishing, the page asking for the
    /// handshake once its bridge exists).
    func replayCustomization() {
        guard !customization.isEmpty else { return }
        applyCustomization()
    }
}
