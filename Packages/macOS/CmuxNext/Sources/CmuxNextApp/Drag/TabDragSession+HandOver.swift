import AppKit
import CmuxNextBridge
import CmuxNextTabs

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
/// and the tab goes to its slot with its neighbours on the strip's one move.
extension TabDragSession {
    struct HandOver {
        let strip: TabStripView
        let tab: StripTabID
        /// The card's rect on screen at the release, in the slot's row.
        let card: CGRect
        /// The card stood in the row as a tab. Otherwise it was let go while it still fell into the row and folded: it
        /// ends that fall where it is and fades, since the strip's tab starts in the row.
        let inRow: Bool
    }

    /// The hand-over of `drag`'s tab to the strip under it; nil for a group, for a drop that is not on a strip's slot,
    /// and under Reduce Motion (the tab is at its slot at once and the card closes, as before).
    func handOver(_ drag: Drag, outcome: TabDragOutcome) -> HandOver? {
        guard case .tab(let id) = drag.source.item, case .strip = outcome, let winner = drag.winner, let slot = winner.proposal.ghostFrame,
              let strip = winner.provider as? TabStripView, !drag.motion.reduceMotion else { return nil }
        let shown = drag.ghost.layout(drag.motion)
        let inRow = shown.cardness < 0.01 && abs(shown.scale - 1) < 0.01 && abs(shown.tab.minY - slot.minY) < 1 && abs(shown.tab.height - slot.height) < 1
        return HandOver(strip: strip, tab: StripTabID(id), card: CGRect(x: shown.tab.minX, y: slot.minY, width: shown.tab.width, height: slot.height), inRow: inRow)
    }

    /// After the drop's command: the strip lists the tab now and the card goes. False when the strip gave the drop up in
    /// this turn (the move was refused): the card lands as it did.
    func take(_ drag: Drag, _ hand: HandOver) -> Bool {
        if hand.strip.awaitsDrop(of: hand.tab) {
            // The store holds the move (its intent, `TabMoves.move`): the strip takes it in this turn, not at its
            // pane's next observation step, so the tab's first frame and the card's last are one commit.
            if case .strip(let stripID, _, _) = drag.outcome { paneController(stripID: stripID)?.syncStripFromStore() }
            hand.strip.syncFromModel()
        }
        if hand.strip.showsDropped(hand.tab) {
            if hand.inRow { drag.ghost.hide() }
            land(drag, at: hand.card, cardness: 0, opacity: hand.inRow ? 1 : 0, scale: 1)
        } else if hand.strip.awaitsDrop(of: hand.tab) {
            // The strip lists nothing now (out of sight, or held while its pane leaves): the card holds still until it does.
            drag.awaited = hand
            land(drag, at: hand.card, cardness: 0, opacity: 1, scale: 1)
        } else {
            return false
        }
        return true
    }

    /// True while a landing card waits for its strip to list the tab (`take`). The wait ends when the strip lists it or
    /// gives the drop up, when the drop has settled, and when the strip left its window.
    func awaitsStrip(_ drag: Drag) -> Bool {
        guard let hand = drag.awaited else { return false }
        if hand.strip.window != nil, hand.strip.awaitsDrop(of: hand.tab), !drag.lifecycle.isEnded { return true }
        drag.awaited = nil
        return false
    }
}
