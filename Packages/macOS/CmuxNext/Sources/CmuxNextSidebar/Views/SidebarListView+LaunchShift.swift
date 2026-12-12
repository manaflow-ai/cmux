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
    /// The same counts for the layouts made before the window was on screen (they build its first frame), reported
    /// beside `shift` as `before_visible`, with `timeline` (each change, its ms since the process start, and whether
    /// the window was visible) and the ms the window was first seen visible: the evidence that what is left out was
    /// never on screen.
    var hidden = SidebarLaunchShift()
    var visibleAtMs: Int?
    var timeline: [String] = []
    /// The layout cache restore: nil none, else whether it had a lead (`sec_top`'s place), and the layouts that drew it.
    var leadRestored: Bool?
    var leadHeldLayouts = 0
}

/// Feeds SidebarLaunchShift: each laid-out list against the one before it, and each move of the clip the person
/// did not make (no scroll-wheel event, no drag), while the launch window lasts. After it, one date compare a pass.
extension SidebarListView {
    func noteLaunchShift(from old: SidebarLayout) {
        // Only what the person can see moves under them: the layouts before the window is ordered in (the snapshot
        // seed, the cache restore, a document that came back before presentation) build its first frame. Counting
        // them read the window making its first frame as a shift: ab2-head-fix counted sec_top inserted in every
        // window while its recorded frames show the sidebar unchanged from frame 0.
        guard launch.counts(), old.rows.count + displayed.rows.count > 0 else { return }
        func frames(_ layout: SidebarLayout) -> [(key: String, y: CGFloat, height: CGFloat)] {
            layout.rows.map { (String(describing: $0.key), $0.y, $0.height) }
        }
        let visible = window?.isVisible == true
        let onScreen = window.map { $0.occlusionState.contains(.visible) } ?? false
        let ms = Int(Date().timeIntervalSince(SidebarLaunchShift.processStart) * 1000)
        if visible, launch.visibleAtMs == nil { launch.visibleAtMs = ms }
        let before = visible ? launch.shift : launch.hidden
        if visible { launch.shift.note(old: frames(old), new: frames(displayed)) } else { launch.hidden.note(old: frames(old), new: frames(displayed)) }
        let after = visible ? launch.shift : launch.hidden
        let changes = (after.insertedAbove - before.insertedAbove, after.movedRows - before.movedRows,
                       after.heightChanges - before.heightChanges, after.removedAbove - before.removedAbove)
        guard changes != (0, 0, 0, 0), launch.timeline.count < 64 else { return }
        let first = displayed.rows.first.map { String(describing: $0.key) } ?? "-"
        launch.timeline.append("\(ms)ms \(visible ? "counted" : "before_visible") window_visible=\(visible) occlusion_visible=\(onScreen) "
            + "insert=\(changes.0) move=\(changes.1) height=\(changes.2) remove=\(changes.3) first=\(first)")
    }

    func noteLaunchScroll() {
        guard launch.counts(), let y = enclosingScrollView?.contentView.bounds.minY else { return }
        defer { launch.clipY = y }
        guard let last = launch.clipY, drag == nil else { return }
        let byPerson = NSApp.currentEvent.map { [.scrollWheel, .swipe, .leftMouseDragged].contains($0.type) } ?? false
        if !byPerson { launch.shift.noteScroll(from: last, to: y) }
    }

    /// `debug.sidebar_rows`' `launch_shift`.
    public func debugLaunchShiftReport() -> [String: Any] {
        var report = launch.shift.report
        report["before_visible"] = launch.hidden.report
        report["visible_at_ms"] = launch.visibleAtMs ?? -1
        report["window_visible_now"] = window?.isVisible == true
        report["timeline"] = launch.timeline
        report["lead"] = ["restored": launch.leadRestored.map { $0 ? "with_lead" : "without_lead" } ?? "no_cache",
                          "held_layouts": launch.leadHeldLayouts, "still_held": launch.lead != nil] as [String: Any]
        return report
    }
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
