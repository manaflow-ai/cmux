#if os(iOS)
import Observation
import SwiftUI

/// The toolbar's local state: expanded or collapsed, address editing, page
/// menu, toolbar swipe.
@MainActor
@Observable
final class ChromeState {
    enum Bar: Equatable { case expanded, collapsed }

    var bar: Bar = .expanded
    /// Side circles (and capsule glyphs); animated on their own ramp.
    var sidesVisible = true
    var editing = false
    var editText = ""
    var menuOpen = false
    /// The open menu is the tab drawer (`TabDrawer`), which stands in for the active chip.
    var drawerOpen = false
    /// The bar's other controls fade out under the open drawer (0) and back as it closes (1).
    var drawerChrome: Double = 1
    /// The bar's controls dim under the page menu; under the drawer they fade out instead.
    var menuDim: Double { menuOpen && !drawerOpen ? 0.3 : 1 }
    /// Horizontal finger offset of a toolbar tab swipe.
    var swipeOffset: CGFloat = 0
    var swiping = false
    /// The swipe in flight is the page's own (`ContentPaging`), not the strip's or the bar's: the
    /// page keeps taking input (its keyboard and first responder stay) until another tab is
    /// active, so a swipe that springs back leaves it exactly as it was. Set with `swiping`.
    var contentPaging = false
    /// A page swipe is moving the page (or settling it).
    var contentPagingActive: Bool { swiping && contentPaging }
    /// The tab the current toolbar swipe last warmed (`TabsDataSource.warmAhead`).
    @ObservationIgnored var swipeWarmed: String?

    /// Accumulated finger travel for the current drag direction.
    @ObservationIgnored private var dragTravel: CGFloat = 0

    func collapse(_ theme: TabsKitTheme) {
        guard bar == .expanded, !editing, !menuOpen else { return }
        withAnimation(theme.motion.resolve(theme.motion.collapse)) { bar = .collapsed }
        withAnimation(theme.motion.resolve(theme.motion.sideOut)) { sidesVisible = false }
    }

    func expand(tap: Bool, _ theme: TabsKitTheme) {
        guard bar == .collapsed else { return }
        withAnimation(theme.motion.resolve(tap ? theme.motion.expandTap : theme.motion.expandScroll)) { bar = .expanded }
        withAnimation(theme.motion.resolve(theme.motion.sideIn)) { sidesVisible = true }
    }

    /// Finger travel on the page (positive = finger moving down). Not
    /// scroll-linked: crossing the threshold starts a time-based spring, as
    /// in Safari.
    func pageDragged(_ dy: CGFloat, _ theme: TabsKitTheme) {
        if (dy > 0) != (dragTravel > 0) { dragTravel = 0 }
        dragTravel += dy
        if dragTravel < -theme.metrics.collapseThreshold { collapse(theme) }
        if dragTravel > theme.metrics.expandThreshold { expand(tap: false, theme) }
    }
}

/// What a page's context calls on the tabs screen (`TabsKitContentContext.reportScroll`,
/// `beginAddressEditing`, `openPageMenu`), set again by each run of the screen's body
/// (`TabsScreen.contentContext`) under `tabs.pageInsets` `settled` and `placed`. A context an older
/// run made calls through this, so it does what the newest one does: a page whose body the host
/// does not run again keeps its context, and its closures would keep that run's copy of the theme
/// and of the screen. Not observed: setting it invalidates nothing.
@MainActor
final class PageActions {
    var scroll: @MainActor (CGFloat) -> Void = { _ in }
    var beginAddressEditing: @MainActor () -> Void = {}
    var openPageMenu: @MainActor (CGRect) -> Void = { _ in }
}
#endif
