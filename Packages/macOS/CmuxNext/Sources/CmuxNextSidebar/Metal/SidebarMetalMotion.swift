import AppKit
import CmuxMetalListCore
import CmuxNextDesign

/// The Metal list's motion, from the tokens today's rows move on: every frame and every fade of an apply on the `.move`
/// spring (`RowMotion.animate`: `SidebarDragSpring.move` and `RowMotion.fade` both take `.move`), a group's chevron
/// and a badge on the same spring as their row (a fold's tagged primitives), hover entry at once and hover exit on
/// `hoverOut` (instant by default, `SidebarRowView.hoverChanged`), the selection never travelling
/// (SIDEBAR-SELECTION-NO-TRAVEL-ANIMATION). With movement off (`Motion.sidebar`), nothing moves.
enum SidebarMetalMotion {
    @MainActor static func motion(in window: NSWindow?) -> ListMotion {
        guard Motion.sidebar.animatesMovement(in: window) else { return .none }
        let move = Motion.sidebar.spring(.move)
        let spring = ListCurve.spring(ListSpring(response: move.response, dampingFraction: move.dampingFraction))
        var motion = ListMotion()
        motion.move = spring
        motion.insert = spring
        motion.insertOffset = 0
        motion.insertScale = 1
        motion.remove = spring
        motion.removeOffset = 0
        motion.primitive = spring
        motion.selection = .none
        motion.hover = .none
        // The sidebar's drag never lifts through the Metal list: the list's own drag runs (`SidebarListView+Drag`).
        motion.lift = .none
        motion.settle = spring
        motion.scroll = ListSpring(response: Motion.sidebar.spring(.scroll).response,
                                   dampingFraction: Motion.sidebar.spring(.scroll).dampingFraction)
        motion.reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        return motion
    }
}
