import AppKit
import CmuxMetalListCore
import CmuxNextDesign

/// The Metal list's motion, from the tokens today's rows move on: every frame and every fade of an apply on the `.move`
/// spring (`RowMotion.animate`: `SidebarDragSpring.move` and `RowMotion.fade` both take `.move`), a group's chevron
/// and a badge on the same spring as their row (a fold's tagged primitives), hover entry at once and hover exit on
/// `hoverOut` (instant by default, `SidebarRowView.hoverChanged`), the selection never travelling
/// (SIDEBAR-SELECTION-NO-TRAVEL-ANIMATION). With movement off (`Motion.sidebar`), nothing moves.
///
/// Today's rows move on additive `CASpringAnimation`s that last until they settle within 0.2% (`springAnimation`), so
/// the Metal rows do too (`ListMotion.additive`, `closedForm`; `springSettle` keeps its 0.2% default): a new row opens
/// from zero height at the top of its run and a removed one closes there (`SidebarRowTransition`), clipped as the row
/// views clip (`insertGrows`, `removeShrinks`).
enum SidebarMetalMotion {
    /// `insert`: a new workspace row's motion for this apply (`sidebar.insertMotion`): its spring for the frames and the
    /// fades, and `travel`, how far the rows' edges travel (`SidebarInsertMotion.travel`; nil the whole distance).
    @MainActor static func motion(in window: NSWindow?, insert: SidebarInsertMotion? = nil, travel: CGFloat? = nil) -> ListMotion {
        guard Motion.sidebar.animatesMovement(in: window) else { return .none }
        let move = curve(.move)
        let spring = insert.map { curve($0.token) } ?? move
        var motion = ListMotion()
        motion.move = spring
        motion.insert = spring
        motion.insertOffset = 0
        motion.insertScale = 1
        motion.remove = spring
        motion.removeOffset = 0
        motion.primitive = move
        motion.selection = .none
        motion.hover = .none
        // The sidebar's drag never lifts through the Metal list: the list's own drag runs (`SidebarListView+Drag`).
        motion.lift = .none
        motion.settle = move
        motion.scroll = ListSpring(response: Motion.sidebar.spring(.scroll).response,
                                   dampingFraction: Motion.sidebar.spring(.scroll).dampingFraction)
        motion.reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        motion.closedForm = true
        motion.additive = true
        motion.insertGrows = true
        motion.removeShrinks = true
        motion.travel = insert == nil ? nil : travel.map(Double.init)
        return motion
    }

    /// `token`'s spring as the Metal list runs it.
    @MainActor static func curve(_ token: MotionSpring) -> ListCurve {
        let spring = Motion.sidebar.spring(token)
        return .spring(ListSpring(response: spring.response, dampingFraction: spring.dampingFraction))
    }

    /// The fade a collapse's hidden rows take (`RowMotion.fadeOut`: `fadeOut` on the fade curve, ease-out).
    @MainActor static var foldFadeOut: ListCurve {
        let seconds = Motion.sidebar.duration(.fadeOut)
        return seconds > 0 ? .timing(duration: seconds, .easeOut) : .none
    }
}
