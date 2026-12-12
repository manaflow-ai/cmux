import CmuxNextDesign

/// The pane's content asks its host whether the pane left the layout (``PaneHostView/isLeaving``): a tab bar keeps the
/// tabs of a pane that a close took out, until the frame that hides the host.
extension PaneHostView: PaneLeaving {
    /// The pane leaves its layout (`LayoutViewContext.retire`). When its content area already shows nothing (a drop
    /// took its last tab's view to another pane in this turn), it hides at once: a close moves only panes that show
    /// their content, never their empty ground.
    func leave() {
        isLeaving = true
        let area = content.subviews.lazy.compactMap { $0 as? PaneContentAreaView }.first
        if area?.showsNothing() == true { leavingPaneLostItsContent() }
    }

    /// Its content went to another pane while it leaves: it hides now, with its ring, so no frame shows its empty
    /// ground. Its retirement still ends as it would (`LayoutViewContext.hideRetiredShown`, `releaseRetired`).
    func leavingPaneLostItsContent() {
        guard isLeaving, !isHidden else { return }
        isHidden = true
        chrome.isHidden = true
    }
}
