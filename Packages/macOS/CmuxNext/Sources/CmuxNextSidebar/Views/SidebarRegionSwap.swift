import AppKit
import CmuxNextDesign

/// Puts a helper app's sidebar (`SidebarRegionReplacement`) over the sidebar's region from the Chief entry
/// down to the last workspace row, or gives the region back to cmux's own sidebar.
///
/// The region is the band above the list (Home, the Chief and the items pinned with them) and the workspace
/// list, less the room the needs-you tray takes at the list's bottom. Everything else stays cmux's and is
/// never covered: the titlebar row, the spaces strip and the Priority view above; the tray, the app sections
/// after the list, the cards and the footer below. The helper's view sits right above the list in the
/// sidebar's view order, so each of those draws over it, and a view clips its layer to its own frame.
///
/// The helper draws only while it says so (`isDrawn`). In every other case (none chosen, not added, still
/// starting, not responding, crashed, quit) and in the sidebar's edit mode, cmux's own sidebar shows,
/// unchanged; a starting helper's view waits in the region, hidden, so the helper draws for the size it gets.
@MainActor
final class SidebarRegionSwap {
    /// The replacement whose changes lay the sidebar out again.
    private weak var watched: (any SidebarRegionReplacement)?
    /// The helper's view now in the region (hidden unless ``isDrawn``); nil while none is chosen.
    private(set) var mounted: NSView?
    /// Whether the helper's view shows in place of cmux's own sidebar.
    private(set) var isDrawn = false

    /// The region in `sidebar`: from the top of the band above the list to the list's bottom, less `trayRoom`.
    static func region(above: NSRect, list: NSRect, trayRoom: CGFloat) -> NSRect {
        let top = min(above.minY, list.minY)
        return NSRect(x: list.minX, y: top, width: list.width, height: max(0, list.maxY - trayRoom - top))
    }

    /// The room the needs-you tray takes over the bottom of the list (`SidebarView.layoutNeedsYou`).
    static func trayRoom(trayHeight: CGFloat) -> CGFloat { trayHeight > 0 ? trayHeight + 2 * Metrics.space2 : 0 }

    /// Called from the sidebar's layout, after the bands and before the tray: compares before it touches
    /// AppKit, and with no helper chosen and none mounted it compares a few references and touches no view.
    /// - Returns: Whether the helper draws the region (cmux's own band and list are then hidden).
    @discardableResult
    func apply(_ replacement: (any SidebarRegionReplacement)?, in sidebar: SidebarView, listFrame: NSRect) -> Bool {
        if replacement == nil, mounted == nil, watched == nil { return false }
        if watched !== replacement {
            watched?.onChange = nil
            watched = replacement
            replacement?.onChange = { [weak sidebar] in sidebar?.needsLayout = true }
        }
        let view = replacement?.view
        if mounted !== view {
            mounted?.removeFromSuperview()
            mounted = view
        }
        let draws = view != nil && replacement?.isDrawn == true && !sidebar.isEditingItems
        if let view {
            if view.superview !== sidebar { sidebar.addSubview(view, positioned: .above, relativeTo: sidebar.edgeFade) }
            let tray = sidebar.isEditingItems ? 0 : sidebar.needsYouTray.preferredHeight
            let frame = Self.region(above: sidebar.aboveFade.frame, list: listFrame, trayRoom: Self.trayRoom(trayHeight: tray))
            if view.frame != frame { view.frame = frame }
            if view.isHidden == draws { view.isHidden = !draws }
        }
        if draws != isDrawn {
            isDrawn = draws
            changed(in: sidebar, helper: view)
        }
        guard draws else { return false }
        for native in [sidebar.aboveFade, sidebar.edgeFade] as [NSView] where !native.isHidden { native.isHidden = true }
        if !sidebar.aboveLine.isHidden { sidebar.aboveLine.isHidden = true }
        return true
    }

    /// The region changed hands: cmux's band shows again (the list's own swap shows the list), what only cmux's
    /// rows open closes, and the keyboard follows the side that shows, so no hidden view keeps it.
    private func changed(in sidebar: SidebarView, helper: NSView?) {
        if !isDrawn, sidebar.aboveFade.isHidden { sidebar.aboveFade.isHidden = false }
        if isDrawn {
            sidebar.list.hoverCards.dismiss(.click)
            if sidebar.list.inlineRename.isActive { sidebar.list.inlineRename.end(commit: false) }
        }
        guard let window = sidebar.window, let responder = window.firstResponder as? NSView else { return }
        if isDrawn, let helper, responder.isDescendant(of: sidebar.edgeFade) || responder.isDescendant(of: sidebar.aboveFade) {
            FocusRoute(.system, "a helper app took over the sidebar region that held the keyboard").moveKeyboard(in: window, to: helper)
        } else if !isDrawn, let helper, responder.isDescendant(of: helper) {
            FocusRoute(.system, "cmux's own sidebar took back the region whose helper held the keyboard").moveKeyboard(in: window, to: sidebar.list)
        }
    }

    /// The view Focus Sidebar gives the keyboard: the helper's while it draws, else cmux's list.
    func keyView(else list: NSView) -> NSView { isDrawn ? mounted ?? list : list }
}
