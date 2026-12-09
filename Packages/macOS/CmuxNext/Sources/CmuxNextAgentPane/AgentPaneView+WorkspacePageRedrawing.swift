import AppKit
public import CmuxNextDesign
import CmuxNextPages

extension AgentPaneView: WorkspacePageRedrawing {
    public var hasDrawnFrame: Bool { model.hasPainted || (model.newTab != nil && model.hasBootPainted) }

    /// Its page drew before, was moved here, and is out of this pane until its frame here: a wait under way, or a move
    /// that its next layout in a window acts on (``placeChromiumMove(at:)``), with no picture of it under the pane.
    /// Shown now, the pane is its bare ground: the window keeps the workspace before it (``WorkspaceFirstFrame``),
    /// whatever size the workspace has.
    public var needsRevealRedraw: Bool {
        guard pageDrawsOverCovers, model.hasPainted else { return false }
        let out = chromiumMoveWait != nil ? holdsPageAway : chromiumMove != nil && page?.showsChromium == true
        return out && !pictureStandsUnderPane
    }

    /// Once the page drew at the size it shows at and is in its pane: a moved page once it shows in place, else after
    /// its redraw there (``whenDrawnAtItsSize(_:)``).
    ///
    /// The redraw alone answered before, at the pane's layout, for a page that last drew at that size. That same layout
    /// sends a moved page out of the window until its frame there, so the window's hold on the workspace before it ended
    /// in the turn it began and the pane showed its bare ground until that frame. A new workspace built on its key
    /// always has its New Tab page wait for such a frame (a film of 2026-12-09, a held New Workspace key: 85 and 30
    /// frames in a row with nothing in the content area). The hold now lasts until the page shows, for
    /// ``PanePaintHold/limit`` at most. A move that lands in the layout it is placed in answers in that layout, and a
    /// page with its picture under the pane answers as before: both swaps stay in the key's turn.
    public func whenRedrawn(_ body: @escaping () -> Void) {
        if pictureStandsUnderPane { redraw.when(self, body) } else { whenDrawnAtItsSize(body) }
    }

    /// The pane that hosts this view draws a picture under it (a moved page's frame from before the move, a saved
    /// page): the pane shows that, not its ground, and the window does not wait for the page.
    private var pictureStandsUnderPane: Bool {
        var next = superview
        while let view = next {
            if let host = view as? any AgentPaneMoveCoverHost { return host.launchImageView != nil }
            next = view.superview
        }
        return false
    }
}
