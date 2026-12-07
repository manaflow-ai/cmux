import AppKit
import CmuxNextDesign

/// Which panes of a close stay at their place, and what a probe reads of a camera in the pass that shows an act
/// (``cameraMoves(on:)``).
extension PaneCommitMotion {
    /// The panes of a close whose content does not ride (a page drawn in its own window) and that only grow where they
    /// are, each at its new rect: they show there from the frame that shows the close, with no move. The room each
    /// takes was the closed pane's, which stays under it to the motion's end, cut where the pane is (`cut`): no hole
    /// opens. The other panes still move; before, one such pane showed the whole close in one frame.
    ///
    /// When another pane showed before the close in a part of such a pane's new rect (even sizing moves that pane
    /// too), that pane would move under a pane that already shows at its new size: two pictures at one place. Then no
    /// pane stays at its place (empty), and the close shows in one frame.
    static func stayed(among staying: [Change], at act: Act) -> [Change] {
        guard act == .close else { return [] }
        let growers = staying.filter { $0.old != $0.new && !$0.host.content.paneRidesCommitMotion && $0.new.contains($0.old) }
        for grower in growers {
            for other in staying where other.host !== grower.host {
                let shared = other.old.intersection(grower.new)
                if !shared.isNull, shared.width > 1, shared.height > 1 { return [] }
            }
        }
        return growers.map { Change(host: $0.host, old: $0.new, new: $0.new) }
    }

    /// A camera of `screen` moves in this pass: the strip's (a new column revealed past the screen's edge) or a row
    /// column's (a new row revealed under rows that overflow). A user's scroll gesture owns the strip's camera.
    static func cameraMoves(on screen: ScreenContentView) -> Bool {
        (!screen.isUserScrolling && screen.scroll.value != screen.scroll.target) || screen.rowsMoving
    }
}
