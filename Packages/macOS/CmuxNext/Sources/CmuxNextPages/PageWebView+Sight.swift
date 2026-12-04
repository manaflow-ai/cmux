import AppKit

extension PageWebView {
    /// Reads whether the page is hidden again, for a view that moved an ancestor of the page inside its window (a pane
    /// took its content back from a parking, a tab came from another pane): AppKit may tell the page nothing then, and
    /// what it held while hidden (``PageShownPushes``) goes once it shows. One walk up the page's ancestors.
    public func sightMayHaveChanged() {
        shownPushes.noteVisibility()
    }

    /// The router's app health ops for this view: the page's heartbeat (``PageNativeOp/pageHeartbeat``)
    /// and its sight (``PageNativeOp/pageSight``).
    func wireHealthOps() {
        router.heartbeat = { [weak self] handled, edits, rest in
            guard let self else { return true }
            reportsUnsavedEdits = edits
            healthFeed?.pageBeat(self, handled: handled, resting: rest)
            return healthFeed?.takesRestBeats ?? true
        }
        // A page asks before it reloads itself (webviews/src/agent-session/acpmux/hiddenRebuild.ts). Leo,
        // 2026-11-29: "every now and then the entire chat re-renders". A page the person sees, or one drawn
        // away for its pane to take back, keeps its document.
        router.inSight = { [weak self] in self.map { $0.isShownForHealth || $0.isDrawnAway } ?? false }
    }
}
