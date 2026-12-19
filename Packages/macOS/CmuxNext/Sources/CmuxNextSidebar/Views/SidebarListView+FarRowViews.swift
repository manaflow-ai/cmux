import AppKit
import CmuxNextDesign

// A ROW VIEW LEFT FAR PAST THE WINDOW. A drop's reload and a model change under a drag keep every row that has a view
// and send it to its place on a spring, wherever that place is (an adopting apply, `adoptRows`); a group that unfolds
// does the same until its move ends. The rows under a tall open group's card stand in the window while the card is
// held, and rest far under it. After a card let go where it lifted their views stood there, kept: an adopting apply
// prunes nothing, and with no change in the model no scroll and no plain move followed to do it. The next lift's
// look found those views and moved them on the drag's spring over the whole distance: the list under the card was
// empty for the refreshes that took (7 to 8 counted on a build), then the rows slid in from the window's edge. A
// first lift, and a lift after a drop that moved the group, had the rows there in the lift's frame.
//
// Two mends. Such a view comes into the drawn rows at its slot, whole, as a row with no view does (`moveInLook`):
// that holds for every way a view is left far (a group unfolded a moment before the lift is another). And the views
// a drop leaves far past the window park when its card has landed (`finishLand` prunes), when the rows' own spring
// has run and none of them is in sight, so the next lift finds no such view. A new lift ends a card still in
// flight first (`endLanding`), so it prunes before its own look too.
//
// A row whose view is in the window and whose place is far outside keeps its spring: it is seen leaving, the spring
// runs on the render server, and the view it leaves far is what the two mends above deal with.
extension SidebarListViewComponents {
    /// Moves row view `view` to `target`, its row's place in a drag's look: on the drag's spring from where it stands,
    /// fading to whole (`SidebarDragSpring`). A view that stands outside the rows the list draws (`drawn`, the
    /// realization rect) and whose place is among them is put there at once instead, whole, with nothing running
    /// on it: on the spring it would cross the whole distance first, with its slot empty meanwhile.
    func moveInLook(_ view: SidebarRowView, to target: NSRect, drawn: NSRect) {
        guard !view.frame.intersects(drawn), target.intersects(drawn) else {
            SidebarDragSpring.move(view, to: target)
            SidebarDragSpring.fade(view, to: 1)
            return
        }
        view.layer?.removeAllAnimations()
        Motion.withoutAnimation {
            view.frame = target
            view.alphaValue = 1
        }
    }
}
