public import AppKit

extension SidebarViewComponents {
    /// The App's window drag, carrying a row drag this sidebar handed it (`onDragHandoff`), is at `screenPoint` over
    /// this sidebar's window. Over the sidebar itself the list takes it back: the drag the press began lifts again as
    /// the list's own (its card under the pointer, its gap, its drop), and the carried drag's gap, outline and
    /// spring-load here end first. True when the list holds it again: the App then ends its drag at once, with no
    /// landing flight and no move of its own.
    public func takesBackDrag(atScreenPoint screenPoint: CGPoint) -> Bool {
        list.takeBackDrag(atScreenPoint: screenPoint) { tabDragExited() }
    }
}

extension SidebarListViewComponents {
    /// Takes back the drag `offerHandoff` gave away, once the App's pointer is inside the sidebar again (the hand-off
    /// waits for a step past its edge, so one point never flips the two). The press lifts its rows as it did (the
    /// same payload, a group's one row as its group) and the card keeps the place in it the hand held, wherever the
    /// rows are now; then the first read puts the card under the pointer and opens its gap. `endCarried` runs just
    /// before the lift. False, and the App keeps carrying it, when this list handed nothing off, the point is not
    /// over the sidebar, the list locks its order, or the press's row is gone.
    func takeBackDrag(atScreenPoint screenPoint: CGPoint, endCarried: () -> Void) -> Bool {
        guard drag == nil, var press, press.cancelled, let grab = press.handedOffGrab, !model.locksReorder,
              let window, let scroll = enclosingScrollView else { return false }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        guard scroll.convert(scroll.bounds, to: nil).contains(windowPoint) else { return false }
        endCarried()
        press.cancelled = false
        press.handedOffGrab = nil
        self.press = press
        beginDrag(press)
        guard let drag else {
            self.press?.cancelled = true
            self.press?.handedOffGrab = grab
            return false
        }
        drag.grabOffsetX = min(max(0, grab.x), drag.lift.frame.width)
        drag.grabOffsetY = min(max(0, grab.y), drag.lift.frame.height)
        drag.lastY = convert(windowPoint, from: nil).y // the hand did not turn: the first read weighs no turn of the card's
        updateDrag(windowPoint: windowPoint)
        return true
    }
}
