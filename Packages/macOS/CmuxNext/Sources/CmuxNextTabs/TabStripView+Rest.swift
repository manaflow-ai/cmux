import AppKit
import QuartzCore

// A strip change costs what can show, not what the strip holds. A relayout that scrolls the strip (a new tab at the
// end of a row that overflows, a reveal) used to give every tab its own scroll animation, and a tab whose rounded
// width the scroll changed by a pixel a size animation and a new layout of its parts along it: a new tab's handler
// grew with every tab of the pane (held Cmd-T in a pane of 200 tabs, 2026-12-08).
//
// A tab RESTS through a change when it cannot show before every scroll in flight has ended and the scroll alone
// moves it. It is put at its place at once, with no motion and no layout of its parts. Nothing of it is inside the
// clip at any time of the move, so no frame differs.
//
// A tab that rested and can show in a later change WAKES first: it takes the scroll parts still in flight that it
// did not take, as they run on the strip's scroll probe (the same travel, curve and begin). So a tab that comes into
// the clip while an earlier scroll still runs moves on with its neighbours, edge to edge, from where a tab that never
// rested would be; it does not start from its end place.
extension TabStripView {
    /// What a tab has to reach to show while the scroll parts in flight run.
    struct Sight {
        /// The scrolling layer's clip, in the cells' coordinates.
        let clip: CGRect
        /// The whole travel of every scroll part in flight, this change's too (`TabStripMove.scrollTravel`).
        let travel: CGFloat
        /// A device pixel: what rounding moves a tab's edge by when the scroll changes.
        let pixel: CGFloat

        /// Whether a tab at `frame` can show before the scrolls in flight end: it is within their travel, and its own
        /// width more (what a tab draws past its frame is less), of the clip.
        func shows(_ frame: CGRect) -> Bool {
            let reach = travel + frame.width
            return frame.maxX >= clip.minX - reach && frame.minX <= clip.maxX + reach
        }
    }

    /// What can show in a change made now (`applyFrames`, after it gave the scroll probe this change's scroll part).
    func sight(scale: CGFloat) -> Sight {
        Sight(clip: scrollingLayer.bounds, travel: TabStripMove.scrollTravel(on: scrollProbe), pixel: 1 / max(scale, 1))
    }

    /// Whether `cell` rests through a change that puts it at `frame` with `opacity`, the scroll moving its region by
    /// `scrolled`: it cannot show (`Sight.shows`), the scroll alone moves it (to the pixel that rounding its edges
    /// takes), and nothing else of the strip moves or holds it (a move of its own in flight, the selection, a close,
    /// a drag). A pinned tab never rests: the fixed band shows it.
    func rests(_ cell: TabCell, _ id: TabID, at frame: CGRect, opacity: Float, scrolled: CGFloat, in sight: Sight) -> Bool {
        guard !cell.item.isPinned, !sight.shows(frame) else { return false }
        let was = cell.frame
        let slack = sight.pixel + 0.01
        guard abs(was.minX - frame.minX - scrolled) <= slack, abs(was.width - frame.width) <= slack,
              was.minY == frame.minY, was.height == frame.height, opacity == cell.layer.opacity else { return false }
        guard id != model.selectedID, !dying.contains(id), drag?.id != id, !groups.isDragged(id) else { return false }
        return !TabStripMove.isMoving(cell.layer)
    }

    /// Puts a resting `cell` at `frame`'s place at once. `move`: the change's move, when it scrolls the cell's region;
    /// the cell notes the first scroll part it did not take (`TabCell.restedSince`). It keeps its size: a pixel that
    /// the scroll's rounding gives or takes is written when it can show, with the layout of its parts.
    /// True when the cell owes something a later change must settle (`wake`, or its exact size).
    func rest(_ cell: TabCell, at frame: CGRect, skipping move: TabStripMove?) -> Bool {
        if let move, cell.restedSince == nil { cell.restedSince = move.generation }
        let was = cell.frame
        if was.origin != frame.origin { cell.setFrame(CGRect(origin: frame.origin, size: was.size), laysOut: false) }
        return cell.restedSince != nil || was.size != frame.size
    }

    /// `cell` does not rest in this change (it can show, or the change moves it by more than the scroll): it takes
    /// the scroll parts in flight that it rested through, so it moves on with the tabs that took them.
    /// `generation`: the change's own move, whose scroll part the caller adds itself.
    func wake(_ cell: TabCell, before generation: Int = .max) {
        guard let since = cell.restedSince else { return }
        cell.restedSince = nil
        guard since < generation else { return }
        TabStripMove.joinScroll(cell.layer, from: scrollProbe, generations: since..<generation)
    }
}
