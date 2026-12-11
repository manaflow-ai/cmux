import AppKit

/// The list's relaunch state: the offset it had at the quit (the layout cache's `scroll_y`) until the rows take it,
/// which stands in for the first viewport's selection reveal, and the first seconds' shift count.
struct SidebarListLaunch {
    var restoredScrollY: CGFloat?
    /// The document's blocks above the first row at the quit, held until the document draws them (SidebarListLaunch+Lead).
    var lead: SidebarLaunchLead?
    /// Row frame and scroll changes in the launch's first seconds (SidebarLaunchShift, `debug.sidebar_rows`).
    var shift = SidebarLaunchShift()
    /// The clip's last top, for the scroll count.
    var clipY: CGFloat?
    /// Whether a change still counts (the launch's first `SidebarLaunchShift.window` seconds); a test counts always.
    var counts: () -> Bool = { SidebarLaunchShift.counts() }
}

/// Feeds SidebarLaunchShift: each laid-out list against the one before it, and each move of the clip the person
/// did not make (no scroll-wheel event, no drag), while the launch window lasts. After it, one date compare a pass.
extension SidebarListView {
    func noteLaunchShift(from old: SidebarLayout) {
        // Only what the person can see moves under them: the layouts before the window is ordered in (the snapshot
        // seed, the cache restore, a document that came back before presentation) build its first frame. Counting
        // them read the window making its first frame as a shift: ab2-head-fix counted sec_top inserted in every
        // window while its recorded frames show the sidebar unchanged from frame 0.
        guard launch.counts(), window?.isVisible == true, old.rows.count + displayed.rows.count > 0 else { return }
        func frames(_ layout: SidebarLayout) -> [(key: String, y: CGFloat, height: CGFloat)] {
            layout.rows.map { (String(describing: $0.key), $0.y, $0.height) }
        }
        launch.shift.note(old: frames(old), new: frames(displayed))
    }

    func noteLaunchScroll() {
        guard launch.counts(), let y = enclosingScrollView?.contentView.bounds.minY else { return }
        defer { launch.clipY = y }
        guard let last = launch.clipY, drag == nil else { return }
        let byPerson = NSApp.currentEvent.map { [.scrollWheel, .swipe, .leftMouseDragged].contains($0.type) } ?? false
        if !byPerson { launch.shift.noteScroll(from: last, to: y) }
    }

    /// `debug.sidebar_rows`' `launch_shift`.
    public func debugLaunchShiftReport() -> [String: Any] { launch.shift.report }
}

extension SidebarListView {
    /// Puts the clip at the saved offset once the rows reach it: the first frame shows the rows the person had in view,
    /// not the top and then a jump. The saved rows draw at their saved heights (SidebarLayoutOptions/reservedHeights),
    /// so the list is as tall as at the quit on its first layout; one with fewer rows since takes its bottom.
    func applyRestoredScroll() {
        guard let target = launch.restoredScrollY, let clip = enclosingScrollView?.contentView, clip.bounds.height > 0, !displayed.rows.isEmpty
        else { return }
        let maxY = max(0, frame.height - clip.bounds.height)
        launch.restoredScrollY = nil
        hasViewport = true
        let y = min(target, maxY)
        launch.clipY = y // the restore is the first frame's offset, not a shift
        guard y != clip.bounds.minY else { return }
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
        enclosingScrollView?.reflectScrolledClipView(clip)
    }
}
