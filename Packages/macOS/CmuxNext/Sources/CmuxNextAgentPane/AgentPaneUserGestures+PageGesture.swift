import Foundation

extension AgentPaneUserGestures {
    /// The clock gestures are timed on (the system uptime; tests set it): a credit a gesture left
    /// (``AgentPaneTransport/startCredit``) is timed on it too.
    var uptime: TimeInterval { now() }

    /// Spends one grant for a page-host call (cmux#83984): the pane's own credit, else the page host's record of
    /// the person's click or key in this page (`PageCallContext.gestureEvent`). The page host keeps that record
    /// per page (Chromium reports each input event to the page it went to), while the pane's credit comes from
    /// its event monitor placing the click by window geometry (``AgentPaneView/judge(_:eventWindow:)``), which
    /// misses some clicks the page really took: the model menu's Sign in over a browser pane opened no terminal.
    /// The page's event counts only when the person ledger backs it as the person's own input
    /// (``personBacks``), within ``answerWindow``, and once: any grant the pane credit paid (this run's or another
    /// call's, ``consume()``) spends every page gesture made before it, so one click never pays for two grants.
    func consume(pageGesture event: TimeInterval?) -> Bool {
        if consume() { return true }
        guard let event, spentPageGesture.map({ event > $0 }) ?? true, uptime - event <= Self.answerWindow,
              personBacks?(event) == true else { return false }
        spentPageGesture = max(event, uptime)
        // The same click cannot also pay for a Return witness.
        recordQuestionReturn(false)
        return true
    }
}
