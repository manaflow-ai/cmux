package import AppKit
package import CmuxNextDesign
package import CmuxNextTabs

/// A tab dropped on a strip's slot goes from the drag's card to the strip, as one thing on one motion.
///
/// The card is the tab's own picture, at the width the tab had in its old strip. It used to fly to the gap the strip held
/// open, on a spring of its own that the main thread steps, and stay drawn until it rested; under it the strip's tab
/// went from that gap to its real slot on the strip's tween. Two things at two places on two clocks: let go beside the
/// gap, or over a slot of another width, the card's last frame and the tab's first did not meet, so the tab's edge and
/// width jumped in one refresh (a film of the dev build, 2026-12-08: "it snaps its width into the new tab position"),
/// and on a busy main thread the card stood still over the tab, short of the gap, for refreshes at a time.
///
/// Now the card flies nowhere. The strip lists the tab in the drop's turn, starting at the card's left edge and width
/// (`TabStripView.dropEnded(committed:card:)`), the card's picture goes in the same commit (`TabDragGhostPanel.hide`),
/// and the tab goes to its slot with its neighbours on the strip's one move. The tab is on the glass once at every
/// refresh: a card let go while it still fell into the row goes in that commit too. It used to end its fall where it
/// stood, fading over the strip's tab, and stood in the wrong place when the strip moved under it (a pane's only tab
/// dropped into the next pane's strip: the emptied pane closes and the strip moves with its pane).
package struct TabDropHandOver {
    package let strip: TabStripView
    package let tab: TabID
    /// The strip the drop's outcome names: the pane whose store holds the move (`take`'s `sync`).
    package let stripID: UUID
    /// The card's rect on screen at the release, in the slot's row (a card still falling into the row: its tab's left
    /// edge and width there, since the strip's tab starts in the row).
    package let card: CGRect

    /// The hand-over of a dragged tab's card (`ghost`, as `motion` shows it) to the strip under it. Nil for a group, for
    /// a drop that is not on a strip's slot, and under Reduce Motion (the tab is at its slot at once and the card closes,
    /// as before).
    package init?(_ payload: TabDragPayload?, on provider: (any TabDropTargetProviding)?, slot: CGRect?, outcome: TabDragOutcome,
                  ghost: TabDragGhostPanel, motion: TabDragGhostMotion) {
        guard case .tab(let id, _, _)? = payload, case .strip(let stripID, _, _) = outcome, let slot, let strip = provider as? TabStripView,
              !motion.reduceMotion else { return nil }
        let shown = ghost.layout(motion)
        self.strip = strip
        self.stripID = stripID
        tab = TabID(id)
        card = CGRect(x: shown.tab.minX, y: slot.minY, width: shown.tab.width, height: slot.height)
    }

    /// The strip's end of the drop: it keeps the card's rect as the start of the tab it waits for.
    package func begin(_ proposal: TabDropProposal?) -> (@MainActor (Bool) -> Void)? {
        strip.dropEnded(committed: proposal, card: card)
    }

    /// After the drop's command: the strip lists the tab now and the card goes. The store holds the move (its intent):
    /// `sync` pushes it into the strip's pane in this turn, not at the pane's next observation step, so the tab's first
    /// frame and the card's last are one commit. Returns the opacity the card lands with at `card` (hidden, it ends its
    /// motion out of sight); nil when the strip gave the drop up in this turn (the move was refused): the card lands as
    /// it did.
    package func take(_ ghost: TabDragGhostPanel, sync: () -> Void) -> CGFloat? {
        if strip.awaitsDrop(of: tab) {
            sync()
            strip.syncFromModel()
        }
        if strip.showsDropped(tab) {
            ghost.hide()
            return 1
        }
        guard strip.awaitsDrop(of: tab) else { return nil }
        // The strip lists nothing now (out of sight, or held while its pane leaves): the card holds still until it does.
        ghost.awaited = self
        return 1
    }
}

extension TabDragGhostPanel {
    /// True while a landing card waits for its strip to list the tab (`TabDropHandOver.take`). The wait ends when the
    /// strip lists it or gives the drop up, when the drop has settled (`ended`), and when the strip left its window.
    package func awaitsStrip(ended: Bool) -> Bool {
        guard let hand = awaited else { return false }
        if hand.strip.window != nil, hand.strip.awaitsDrop(of: hand.tab), !ended { return true }
        awaited = nil
        return false
    }
}
